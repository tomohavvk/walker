# Walker — Real-Time Location Sharing App

## Огляд
Мобільний додаток для шерингу геолокації в реальному часі між пристроями через групи. 
Пристрої створюють/приєднуються до груп, діляться своїм місцезнаходженням з іншими 
учасниками групи, та спілкуються через груповий чат.

## Стек технологій

### Backend (Go)
- **HTTP/WS фреймворк**: Gin
- **ORM**: GORM з PostgreSQL драйвером
- **БД**: PostgreSQL + TimescaleDB (для time-series даних локацій)
- **WebSocket**: gorilla/websocket
- **Міграції**: golang-migrate
- **Конфігурація**: caarlos0/env (env-змінні)

### Frontend (iOS, SwiftUI)
- **Мінімальна версія**: iOS 17+
- **UI**: SwiftUI (NavigationStack, НЕ NavigationView)
- **Карта**: MapKit (MKMapView через UIViewRepresentable, satellite mode)
- **Мережа**: URLSessionWebSocketTask (нативний WebSocket)
- **Локальне сховище**: CoreData для історії локацій
- **Реактивність**: Combine (ObservableObject + @Published)

## Архітектура

### Backend — Layered Architecture
```
cmd/main.go                    → Точка входу, bootstrap
config/                        → Конфігурація через env-змінні
db/                            → Міграції (golang-migrate)
internal/
  ├── api/
  │   ├── routes.go            → Health-check ендпоінти
  │   └── ws/
  │       ├── routes.go        → WebSocket upgrade endpoint
  │       ├── handler.go       → Обробка WS-повідомлень
  │       └── hub.go           → Менеджер WS-з'єднань
  ├── middleware/
  │   └── auth.go              → ✅ [НОВИЙ] Аутентифікація пристроїв
  ├── protocol/
  │   ├── views/               → Response DTO
  │   └── ws/                  → WS message types (in/out)
  ├── repository/              → Data Access Layer (GORM)
  ├── service/                 → ✅ Бізнес-логіка + валідація + авторизація
  └── util/
```

### Frontend (iOS) — MVVM
```
walker/
  ├── App/
  │   └── WalkerApp.swift         → @main entry point
  ├── Config/
  │   └── AppConfig.swift         → ✅ [НОВИЙ] Конфігурація (server URL тощо)
  ├── Views/
  │   ├── Map/
  │   │   ├── MapView.swift       → MKMapView wrapper
  │   │   └── PolylineHelper.swift
  │   ├── Groups/
  │   │   ├── GroupsListView.swift
  │   │   ├── GroupDetailView.swift  → Чат + локації учасників
  │   │   ├── CreateGroupView.swift
  │   │   └── GroupRowView.swift
  │   └── Main/
  │       └── ContentView.swift    → Карта + sheet overlay
  ├── ViewModels/                  → ✅ Окремо від DTO!
  │   ├── GroupsViewModel.swift
  │   ├── GroupDetailViewModel.swift
  │   ├── CreateGroupViewModel.swift
  │   └── LocationViewModel.swift
  ├── Models/                      → Чисті Codable struct (не ObservableObject!)
  │   ├── LocationDTO.swift
  │   ├── GroupDTO.swift
  │   ├── GroupMessageDTO.swift
  │   └── DeviceLocationDTO.swift
  ├── Network/
  │   ├── WebSocketClient.swift    → WS-з'єднання
  │   ├── MessageHandler.swift     → Обробка вхідних повідомлень
  │   └── MessageSender.swift      → Відправка повідомлень
  ├── Services/
  │   ├── LocationService.swift    → CLLocationManager wrapper
  │   └── LocationRecordingService.swift → CoreData persistence
  └── Persistence/
      └── CoreDataStack.swift
```

## База даних

### Таблиці

```sql
-- 1. Пристрої
CREATE TABLE devices (
    id VARCHAR(64) PRIMARY KEY,
    status VARCHAR(7) NOT NULL DEFAULT 'offline',  -- 'online' / 'offline'
    remote_addr INET,
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- 2. Локації пристроїв (TimescaleDB hypertable, chunk = 1 місяць)
CREATE TABLE device_locations (
    device_id VARCHAR(64) REFERENCES devices(id),
    latitude NUMERIC NOT NULL,
    longitude NUMERIC NOT NULL,
    accuracy NUMERIC,
    altitude NUMERIC,
    speed NUMERIC,
    bearing NUMERIC,
    altitude_accuracy NUMERIC,
    time TIMESTAMP NOT NULL,
    UNIQUE(device_id, time)
);
SELECT create_hypertable('device_locations', 'time', chunk_time_interval => INTERVAL '1 month');

-- 3. Групи
CREATE TABLE groups (
    id VARCHAR(21) PRIMARY KEY,           -- nanoid
    owner_device_id VARCHAR(64) REFERENCES devices(id),
    name VARCHAR(128) NOT NULL,
    is_public BOOLEAN NOT NULL DEFAULT false,
    public_id VARCHAR(32) UNIQUE,
    description VARCHAR(256),
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);
-- Trigram індекси для пошуку
CREATE INDEX idx_groups_name_trgm ON groups USING gin(name gin_trgm_ops);
CREATE INDEX idx_groups_public_id_trgm ON groups USING gin(public_id gin_trgm_ops);

-- 4. Членство в групах
CREATE TABLE devices_groups (
    device_id VARCHAR(64) REFERENCES devices(id),
    group_id VARCHAR(21) REFERENCES groups(id),
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    UNIQUE(device_id, group_id)
);

-- 5. Повідомлення в групах (TimescaleDB hypertable)
CREATE TABLE group_messages (
    group_id VARCHAR(21) REFERENCES groups(id),
    author_device_id VARCHAR(64) REFERENCES devices(id),
    message VARCHAR(512) NOT NULL,
    created_at TIMESTAMP NOT NULL DEFAULT NOW()
);
SELECT create_hypertable('group_messages', 'created_at', chunk_time_interval => INTERVAL '1 month');
```

## WebSocket протокол

### З'єднання
```
GET /api/v1/ws/:deviceId
```

### Формат повідомлень
```json
{
  "type": "message_type",
  "data": { ... }
}
```

### Типи повідомлень

| Тип | Напрямок | Дані | Опис |
|-----|----------|------|------|
| `persist_location` | client→server | `{locations: [{latitude, longitude, accuracy, altitude, speed, bearing, altitude_accuracy, time}]}` | Батч-збереження GPS-координат |
| `create_group` | client→server | `{id, name, is_public, public_id?, description?}` | Створити групу (nanoid генерується на клієнті) |
| `join_group` | client→server | `{group_id}` | Приєднатися до групи |
| `get_groups` | client→server | `{limit, offset}` | Отримати свої групи |
| `search_groups` | client→server | `{filter, limit, offset}` | Пошук публічних груп (trigram) |
| `group_devices_locations` | client→server | `{group_id}` | Останні локації online-учасників |
| `create_group_message` | client→server | `{group_id, message}` | Надіслати повідомлення в групу |
| `get_group_messages` | client→server | `{group_id, limit, offset}` | Історія повідомлень |
| `is_public_id_available` | client→server | `{public_id}` | Перевірка зайнятості public_id |
| `error` | server→client | `{error: "message"}` | Помилка |

Broadcast: `create_group_message` — при отриманні нового повідомлення Hub розсилає його 
всім online-учасникам групи через WS.

## Hub (WebSocket менеджер)

```
Hub {
    clients: map[deviceId]*Client     // Активні з'єднання
    register: chan *Client             // Нове з'єднання
    unregister: chan *Client           // Відключення
    broadcastGroupMessage: chan *Msg   // Broadcast в групу
}
```

- При register: пристрій → status='online' в БД
- При unregister: пристрій → status='offline'
- При broadcast: отримати online-учасників групи з БД → відправити кожному

## iOS карта

- Тип: satellite
- Tracking: followWithHeading
- Polylines: червоні лінії з історії локацій (CoreData)
- Маркери учасників: зелені кружечки на останніх позиціях
- Розділення polylines якщо відстань між точками > 200м
- Очищення overlay при > 100 елементів

## iOS стан

- Search groups: debounce 0.4с → WS запит
- Public ID validation: debounce 0.3с → WS запит
- Локації інших учасників: Timer polling кожні 5 секунд
- Location updates: background mode enabled, accuracy залежить від стану батареї

## HTTP ендпоінти (крім WS)

```
GET /probes/readiness → {"status": "ready"}
GET /probes/liveness  → {"status": "live"}
```

## Конфігурація (backend, env-змінні)

```
DB_HOST=localhost (default)
DB_PORT=5432
DB_NAME=walker_service
DB_USER=root
DB_PASSWORD=password
DB_MAX_CONNECTIONS=10
SERVER_HOST=0.0.0.0
SERVER_PORT=8080
LOG_LEVEL=-4 (debug)
```

---

# ✅ ВИПРАВЛЕННЯ ТА ПОКРАЩЕННЯ (обов'язкові)

## 1. Безпека — Аутентифікація пристроїв
- Додати token-based аутентифікацію: при першому з'єднанні пристрій отримує 
  API-токен (зберігається в Keychain на iOS). Усі наступні з'єднання — з токеном
  у header `Authorization: Bearer <token>`.
- Backend: middleware валідує токен перед WebSocket upgrade.
- Ендпоінт реєстрації: `POST /api/v1/devices/register` → повертає `{device_id, token}`.

## 2. Безпека — Авторизація операцій
- ✅ Перевіряти членство в групі ПЕРЕД: get_group_messages, group_devices_locations, 
  create_group_message.
- Приватні групи: додати механізм invite-link (генерується власником).
- Тільки owner може видалити групу.

## 3. Безпека — Шифрування
- Використовувати `wss://` замість `ws://`.
- На iOS: certificate pinning для production.

## 4. Backend — Service layer з бізнес-логікою
- Валідація вхідних даних (довжина name, формат coordinates, розумність timestamp).
- Авторизаційні перевірки (членство в групі, ownership).
- Enforce pagination limits (max 100 елементів).
- Не передавати сирі DB-помилки клієнту.

## 5. Backend — Hub оптимізація
- Кешувати online device IDs per group (in-memory), оновлювати при register/unregister,
  замість DB-запиту на кожен broadcast.
- Додати backpressure: буферизований канал для broadcast.

## 6. Backend — Міграції
- Виправити down-міграцію: коректно видаляти ВСІ таблиці у правильному порядку.

## 7. Backend — Rate limiting
- Додати rate limit на WS-повідомлення per device (наприклад, 60 msg/хвилина).

## 8. iOS — Конфігурація
- Винести server URL у AppConfig (НЕ хардкодити IP).
- Усі magic numbers → іменовані константи.

## 9. iOS — Архітектура
- Чітко розділити DTO (Codable struct) і ViewModel (ObservableObject class).
- Dependency Injection через Environment або init-параметри, НЕ глобальні синглтони.
- Використовувати NavigationStack замість deprecated NavigationView.
- Прибрати unused `import Get`.

## 10. iOS — Стабільність
- Замінити `UIDevice.current.identifierForVendor!` на safe unwrap з fallback на UUID().
- Правильно відміняти Timer у GroupDetailView (onDisappear).
- Exponential backoff при реконнекті WS (замість фіксованих 5с).
- Замінити print() на os.Logger.

## 11. iOS — Offline
- Додати чергу неадоставлених повідомлень, відправляти при реконнекті.

## 12. Тестування
- Backend: unit-тести для service layer, integration-тести для repository.
- iOS: unit-тести для ViewModel логіки.

## 13. Прибрати мертвий код
- iOS: прибрати FooterView заглушки (Settings, Profile, Notifications — не реалізовані).
- iOS: прибрати NotImplementedAlert.
- Backend: прибрати закоментований pprof/goroutine monitoring код.
