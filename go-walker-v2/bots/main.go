// Bots — activity simulator. See README.md.
//
// Registers N fake devices, opens a WS per bot, has a subset create public
// groups and the rest join existing groups (including any group we chose to
// make discoverable for the real user device via -group-share-with). Then
// every bot chatters in its groups on a timer.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"math"
	"math/rand"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/websocket"
)

// -- wire types (duplicated here rather than importing the server package so
// this binary stays a thin client; server refactors shouldn't ripple in).

type envelope struct {
	Type string          `json:"type"`
	Data json.RawMessage `json:"data"`
}

type groupView struct {
	Id          string  `json:"id"`
	Name        string  `json:"name"`
	IsPublic    bool    `json:"is_public"`
	PublicId    *string `json:"public_id,omitempty"`
	IsJoined    bool    `json:"is_joined"`
	OwnerUserId string  `json:"owner_user_id,omitempty"`
}

type getGroupsOut struct {
	Groups []groupView `json:"groups"`
}

type directMessageView struct {
	Id              string `json:"id"`
	ConversationId  string `json:"conversation_id"`
	AuthorUserId    string `json:"author_user_id"`
	RecipientUserId string `json:"recipient_user_id"`
	Message         string `json:"message"`
}

type sendDirectMessageOut struct {
	Message directMessageView `json:"message"`
}

type searchGroupsOut struct {
	Groups []groupView `json:"groups"`
}

// contactView mirrors the server's views.ContactView — we only need the
// fields that drive the auto-accept flow (user_id + status) so most of it
// is elided.
type contactView struct {
	UserId string `json:"user_id"`
	Status string `json:"status"`
}

// contactRequestReceivedOut is the server-push B receives when A sends a
// contact request. The UserId inside the inner ContactView is A's id — i.e.
// the value we echo back as contact_user_id on accept_contact_request.
type contactRequestReceivedOut struct {
	Contact contactView `json:"contact"`
}

// getContactsOut is the reply to a get_contacts probe. Used on startup to
// drain any pending_in rows that accumulated while the bot was offline.
type getContactsOut struct {
	Contacts []contactView `json:"contacts"`
	IsDelta  bool          `json:"is_delta"`
}

// --- bot ---

type bot struct {
	idx        int
	username   string
	password   string
	userId     string
	deviceId   string
	deviceName string
	name       string
	token      string
	conn       *websocket.Conn
	writeMu    sync.Mutex

	inbox chan envelope // parsed server frames; bounded, drops on overflow

	mu     sync.Mutex
	groups []string // ids the bot is a member of

	// Random-walk state (degrees).
	lat, lon   float64
	bearingDeg float64 // heading in degrees; drifts over time
	speedMps   float64 // current walking speed, m/s
}

func (b *bot) send(kind string, data any) error {
	raw, err := json.Marshal(data)
	if err != nil {
		return err
	}
	payload, err := json.Marshal(envelope{Type: kind, Data: raw})
	if err != nil {
		return err
	}
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	return b.conn.WriteMessage(websocket.TextMessage, payload)
}

func (b *bot) addGroup(id string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, g := range b.groups {
		if g == id {
			return
		}
	}
	b.groups = append(b.groups, id)
}

func (b *bot) randomGroup(r *rand.Rand) string {
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.groups) == 0 {
		return ""
	}
	return b.groups[r.Intn(len(b.groups))]
}

// --- flow ---
var (
	flagN              = flag.Int("n", 10, "number of bots")
	flagServer         = flag.String("server", "http://localhost:8080", "base URL of Go server")
	flagMsgEvery       = flag.Duration("msg-every", 15*time.Second, "per-bot chat interval")
	flagGroupCount     = flag.Int("group-count", 1, "number of groups bots will create")
	flagGroupShareWith = flag.String("group-share-with", "", "if set, one group is made public with a well-known public_id so the real device can search+join")
	flagSeed           = flag.Int64("seed", 0, "rng seed; 0 = random each run")
	flagLocEvery       = flag.Duration("loc-every", 10*time.Second, "per-bot location push interval")
	flagCenterLat      = flag.Float64("center-lat", 48.52034151250915, "walk area center latitude")
	flagCenterLon      = flag.Float64("center-lon", 25.066818781732763, "walk area center longitude")
	flagRadiusKm       = flag.Float64("radius-km", 100.0, "walk area radius in km")
	flagStateFile      = flag.String("state", "bots/state.json", "path to persisted bot identities (device_id/token/name)")
)

// persistedBot is the on-disk shape — just enough to skip re-registration on
// subsequent runs so the same virtual devices keep their groups/messages.
type persistedBot struct {
	Username   string `json:"username"`
	Password   string `json:"password"`
	UserId     string `json:"user_id"`
	DeviceId   string `json:"device_id"`
	DeviceName string `json:"device_name"`
	Token      string `json:"token"`
}

func loadState(path string) []persistedBot {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var out []persistedBot
	if json.Unmarshal(data, &out) != nil {
		return nil
	}
	return out
}

func saveState(path string, bots []*bot) {
	out := make([]persistedBot, 0, len(bots))
	for _, b := range bots {
		out = append(out, persistedBot{
			Username:   b.username,
			Password:   b.password,
			UserId:     b.userId,
			DeviceId:   b.deviceId,
			DeviceName: b.deviceName,
			Token:      b.token,
		})
	}
	data, err := json.MarshalIndent(out, "", "  ")
	if err != nil {
		return
	}
	// Atomic-ish: write temp then rename, so a Ctrl+C mid-write doesn't
	// leave a half-file that kills the next run's load.
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		log.Printf("save state: %v", err)
		return
	}
	if err := os.Rename(tmp, path); err != nil {
		log.Printf("save state rename: %v", err)
	}
}

func main() {
	flag.Parse()

	seed := *flagSeed
	if seed == 0 {
		seed = time.Now().UnixNano()
	}
	rng := rand.New(rand.NewSource(seed))

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGINT, syscall.SIGTERM)
	go func() { <-sigs; log.Println("shutting down..."); cancel() }()

	// Hydrate prior identities so re-runs don't spawn fresh UUIDs every time
	// (which would orphan old groups/messages). Missing slots get new
	// devices registered; extras beyond -n are kept in the file but idle
	// this run.
	saved := loadState(*flagStateFile)
	bots := make([]*bot, 0, *flagN)
	for i := 0; i < *flagN; i++ {
		b := &bot{idx: i, name: fmt.Sprintf("bot-%03d", i)}
		b.deviceName = fmt.Sprintf("bot-%03d", i)
		// Derive stable creds up front — if state.json is missing, a /login
		// against a server that remembers us from a previous seed-equal run
		// still succeeds.
		b.username, b.password = deriveCreds(seed, i)

		hadSaved := false
		if i < len(saved) && saved[i].Username != "" {
			b.username = saved[i].Username
			b.password = saved[i].Password
			b.userId = saved[i].UserId
			b.deviceId = saved[i].DeviceId
			if saved[i].DeviceName != "" {
				b.deviceName = saved[i].DeviceName
			}
			b.token = saved[i].Token
			hadSaved = true
		}
		if b.deviceId == "" {
			b.deviceId = uuid.NewString()
		}

		if err := authenticateBot(b, hadSaved); err != nil {
			log.Printf("[%s] auth failed: %v", b.name, err)
			continue
		}

		if err := connectBot(ctx, b); err != nil {
			// Token might be stale (server wiped DB). Retry with fresh
			// signup so one-off resets don't require deleting state.json.
			log.Printf("[%s] connect failed (%v); re-signing up with new device", b.name, err)
			b.deviceId = uuid.NewString()
			b.token = ""
			b.userId = ""
			if err := signupBot(b); err != nil {
				log.Printf("[%s] re-signup failed: %v", b.name, err)
				continue
			}
			if err := connectBot(ctx, b); err != nil {
				log.Printf("[%s] connect still failed: %v", b.name, err)
				continue
			}
		}
		bots = append(bots, b)
	}
	// Persist immediately after setup; any re-registrations above need to
	// land on disk even if the user Ctrl+C's before chat starts.
	saveState(*flagStateFile, bots)
	if len(bots) == 0 {
		log.Fatal("no bots came up")
	}
	log.Printf("connected %d/%d bots", len(bots), *flagN)

	// Let the hub settle before we start bombarding it.
	time.Sleep(500 * time.Millisecond)

	// device_name was set at signup/login — no need to push it over WS.

	// First N bots create groups; one of them is optionally made discoverable.
	creatorCount := *flagGroupCount
	if creatorCount > len(bots) {
		creatorCount = len(bots)
	}
	createdGroupIds := make([]string, 0, creatorCount)
	var sharePublicId string
	if *flagGroupShareWith != "" {
		sharePublicId = fmt.Sprintf("bots-%d", seed%100000)
	}

	// Discover existing bot groups from prior runs and reuse them instead
	// of spawning duplicates every launch. We look up by two probes:
	//   • name prefix "Bot Group" — catches the regular groups
	//   • public_id — catches the shareable slot, whose name is unrelated
	// SearchGroups returns public groups, and is_joined per the caller —
	// that's fine, we only care about id/public_id/name here.
	existingByName := map[string]string{}     // name -> id
	existingByPublicId := map[string]string{} // publicId -> id
	probe := func(b *bot, filter string) {
		if err := b.send("search_groups", map[string]any{
			"filter": filter, "limit": 100, "offset": 0,
		}); err != nil {
			log.Printf("probe send err (%q): %v", filter, err)
			return
		}
		env, ok := b.waitFor("search_groups", 5*time.Second)
		if !ok {
			log.Printf("probe timeout (%q)", filter)
			return
		}
		var out searchGroupsOut
		if err := json.Unmarshal(env.Data, &out); err != nil {
			log.Printf("probe decode err (%q): %v", filter, err)
			return
		}
		log.Printf("probe %q → %d groups", filter, len(out.Groups))
		for _, g := range out.Groups {
			pid := ""
			if g.PublicId != nil {
				pid = *g.PublicId
			}
			log.Printf("  • id=%s name=%q public_id=%q", g.Id, g.Name, pid)
			if strings.HasPrefix(g.Name, "Bot Group ") {
				existingByName[g.Name] = g.Id
			}
			if g.PublicId != nil {
				existingByPublicId[*g.PublicId] = g.Id
			}
		}
	}
	probe(bots[0], "Bot Group")
	if sharePublicId != "" {
		probe(bots[0], sharePublicId)
	}

	// If slot 0's group already exists under a different public_id from a
	// prior run (seed is time-based, so sharePublicId changes every launch),
	// adopt the existing public_id instead of generating a new one. Keeps
	// the iOS-side search query stable across bot restarts too — check the
	// latest log line for the current value.
	if sharePublicId != "" {
		// existing "Bot Group 0" from a prior run wins over today's seed.
		if id, ok := existingByName["Bot Group 0"]; ok {
			// Find its public_id by reverse lookup on existingByPublicId.
			for pid, gid := range existingByPublicId {
				if gid == id {
					sharePublicId = pid
					break
				}
			}
		}
	}

	for i := 0; i < creatorCount; i++ {
		gname := fmt.Sprintf("Bot Group %d", i)
		// Prefer name match — it's stable across runs. Public_id is only a
		// tiebreaker for slot 0 when name search somehow missed.
		if id, ok := existingByName[gname]; ok {
			log.Printf("reusing group %q id=%s", gname, id)
			createdGroupIds = append(createdGroupIds, id)
			_ = bots[i].send("join_group", map[string]string{"group_id": id})
			bots[i].addGroup(id)
			continue
		}
		if i == 0 && sharePublicId != "" {
			if id, ok := existingByPublicId[sharePublicId]; ok {
				log.Printf("reusing shareable group id=%s public_id=%s", id, sharePublicId)
				createdGroupIds = append(createdGroupIds, id)
				_ = bots[i].send("join_group", map[string]string{"group_id": id})
				bots[i].addGroup(id)
				continue
			}
		}
		gid := nanoid21(rng)
		var pubId *string
		if i == 0 && sharePublicId != "" {
			p := sharePublicId
			pubId = &p
			log.Printf("shareable group public_id=%s (search for this in the iOS app)", p)
		}
		body := map[string]any{
			"id":        gid,
			"name":      gname,
			"is_public": true,
			"public_id": pubId,
		}
		if err := bots[i].send("create_group", body); err != nil {
			log.Printf("[%s] create_group: %v", bots[i].name, err)
			continue
		}
		bots[i].addGroup(gid)
		createdGroupIds = append(createdGroupIds, gid)
	}

	// Remaining bots join a random created group each (spread the load).
	time.Sleep(500 * time.Millisecond)
	for i := creatorCount; i < len(bots); i++ {
		if len(createdGroupIds) == 0 {
			break
		}
		gid := createdGroupIds[rng.Intn(len(createdGroupIds))]
		if err := bots[i].send("join_group", map[string]string{"group_id": gid}); err != nil {
			log.Printf("[%s] join_group: %v", bots[i].name, err)
			continue
		}
		bots[i].addGroup(gid)
	}

	// If the user asked to be invited in, add their real device to the
	// shareable group so bots' messages reach them. The server treats
	// join_group by public_id vs group_id transparently through group_id,
	// but here we have the group_id directly.
	if *flagGroupShareWith != "" && len(createdGroupIds) > 0 {
		log.Printf("real device %s can discover group via search (public_id=%s) and tap Join",
			*flagGroupShareWith, sharePublicId)
	}

	// Seed each bot's starting point uniformly inside the disk, then kick
	// off its walk. Sqrt on the radius gives uniform distribution (not
	// bunched at center).
	for _, b := range bots {
		r := *flagRadiusKm * 1000 * math.Sqrt(rng.Float64())
		theta := rng.Float64() * 2 * 3.141592653589793
		dN := r * math.Cos(theta) // north offset, meters
		dE := r * math.Sin(theta) // east offset, meters
		b.lat, b.lon = offsetMeters(*flagCenterLat, *flagCenterLon, dN, dE)
		b.bearingDeg = rng.Float64() * 360
		b.speedMps = 0.8 + rng.Float64()*1.6 // 0.8–2.4 m/s (walk–jog)
	}

	// Location loop — random walk that stays inside the radius.
	var wg sync.WaitGroup
	for _, b := range bots {
		wg.Add(1)
		go func(b *bot) {
			defer wg.Done()
			time.Sleep(time.Duration(rng.Int63n(int64(*flagLocEvery))))
			tick := time.NewTicker(*flagLocEvery)
			defer tick.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-tick.C:
					stepBot(b, rng, *flagLocEvery, *flagCenterLat, *flagCenterLon, *flagRadiusKm*1000)
					loc := map[string]any{
						"latitude":          b.lat,
						"longitude":         b.lon,
						"accuracy":          5.0,
						"altitude":          300.0,
						"speed":             b.speedMps,
						"time":              time.Now().UnixMilli(),
						"bearing":           b.bearingDeg,
						"altitude_accuracy": 5.0,
					}
					if err := b.send("persist_location", map[string]any{
						"locations": []any{loc},
					}); err != nil {
						log.Printf("[%s] loc err: %v", b.name, err)
						return
					}
				}
			}
		}(b)
	}

	// Chatter loop — each bot on its own ticker, jittered so we don't
	// hammer the hub in lockstep.
	for _, b := range bots {
		wg.Add(1)
		go func(b *bot) {
			defer wg.Done()
			// Jitter: stagger start within the interval window.
			time.Sleep(time.Duration(rng.Int63n(int64(*flagMsgEvery))))
			tick := time.NewTicker(*flagMsgEvery)
			defer tick.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-tick.C:
					gid := b.randomGroup(rng)
					if gid == "" {
						continue
					}
					msg := sampleMessage(rng)
					if err := b.send("create_group_message", map[string]string{
						"group_id": gid,
						"message":  msg,
					}); err != nil {
						log.Printf("[%s] chat err: %v", b.name, err)
						return
					}
				}
			}
		}(b)
	}

	// DM auto-reply — each bot drains its inbox and replies to any DM
	// addressed to it by someone else. We don't await anything after
	// setup, so owning the inbox here is fine.
	for _, b := range bots {
		wg.Add(1)
		go func(b *bot) {
			defer wg.Done()
			replyLoop(ctx, b, rng)
		}(b)
	}

	wg.Wait()
	log.Println("bye.")
}

var dmReplies = []string{
	"hey!", "what's up?", "on the move 👟", "busy rn, ttyl",
	"k", "cool cool", "saw that", "📍 pin incoming",
	"send loc?", "meet at the spot", "5 min",
}

// replyLoop consumes the bot's inbox and reacts to DMs + contact requests.
// Other frame types fall through the switch and are dropped.
func replyLoop(ctx context.Context, b *bot, rng *rand.Rand) {
	// Small random cooldown per conversation so we don't ping-pong
	// infinitely when two bots DM each other.
	lastReply := map[string]time.Time{}
	// Conversations we've already kicked off a 5s spam loop for — on
	// first inbound DM per conversation we start a goroutine that
	// writes a random message every 5s until ctx is done. Keyed by
	// conversation_id. Only touched from this loop (single-threaded).
	spamming := map[string]bool{}
	// Drain pending_in contact rows from when the bot was offline. The
	// reply to this get_contacts lands back in the inbox and is handled
	// by the switch below like any other frame. Jitter keeps N bots from
	// hammering the DB in lockstep right after connect.
	time.AfterFunc(time.Duration(500+rng.Intn(2000))*time.Millisecond, func() {
		_ = b.send("get_contacts", map[string]any{
			"limit": 200, "offset": 0,
		})
	})
	for {
		select {
		case <-ctx.Done():
			return
		case env, ok := <-b.inbox:
			if !ok {
				return
			}
			switch env.Type {
			case "get_contacts":
				// Startup drain: flip any pending_in row to accepted so
				// requests sent while we were offline still resolve. We
				// don't bother with delta/pagination — the bot contact
				// graph is always small.
				var out getContactsOut
				if json.Unmarshal(env.Data, &out) != nil {
					continue
				}
				for _, c := range out.Contacts {
					if c.Status != "pending_in" || c.UserId == "" {
						continue
					}
					if err := b.send("accept_contact_request", map[string]string{
						"contact_user_id": c.UserId,
					}); err != nil {
						log.Printf("[%s] drain accept err: %v", b.name, err)
						return
					}
				}
			case "contact_request_received":
				// Auto-accept any incoming contact request. ContactView.user_id
				// from the receiver's perspective is the REQUESTER's id, which
				// is exactly what accept_contact_request expects as
				// contact_user_id.
				var out contactRequestReceivedOut
				if json.Unmarshal(env.Data, &out) != nil {
					continue
				}
				if out.Contact.UserId == "" || out.Contact.Status != "pending_in" {
					continue
				}
				// Tiny delay — looks less robotic and gives the requester a
				// chance to render their pending row before it flips.
				time.Sleep(time.Duration(500+rng.Intn(1500)) * time.Millisecond)
				if err := b.send("accept_contact_request", map[string]string{
					"contact_user_id": out.Contact.UserId,
				}); err != nil {
					log.Printf("[%s] accept_contact_request err: %v", b.name, err)
					return
				}
			case "send_direct_message":
				var out sendDirectMessageOut
				if json.Unmarshal(env.Data, &out) != nil {
					continue
				}
				m := out.Message
				// Only react to inbound messages addressed to us.
				if m.RecipientUserId != b.userId || m.AuthorUserId == b.userId {
					continue
				}
				if t, ok := lastReply[m.ConversationId]; ok && time.Since(t) < 4*time.Second {
					continue
				}
				lastReply[m.ConversationId] = time.Now()
				// Tiny human-ish delay before replying.
				time.Sleep(time.Duration(400+rng.Intn(1200)) * time.Millisecond)
				reply := fmt.Sprintf("%s: %s", b.name, dmReplies[rng.Intn(len(dmReplies))])
				if err := b.send("send_direct_message", map[string]string{
					"conversation_id": m.ConversationId,
					"message":         reply,
				}); err != nil {
					log.Printf("[%s] dm reply err: %v", b.name, err)
					return
				}
				// First inbound DM in this conversation → start a
				// background spammer that writes a random message
				// every 5s. Useful for stress-testing the chat UI's
				// mid-scroll insert / badge / landing paths with real
				// server-driven traffic. Runs until ctx is cancelled;
				// no stop condition on silence so the stream is
				// deterministic.
				if !spamming[m.ConversationId] {
					spamming[m.ConversationId] = true
					convoId := m.ConversationId
					seed := rng.Int63()
					go spamConversation(ctx, b, convoId, seed)
				}
			}
		}
	}
}

// spamConversation writes a random dmReplies line to the given DM
// conversation every 5s until ctx is cancelled. Spawned from replyLoop
// on the first inbound DM per conversation — used to stress-test the
// chat UI with a steady stream of server-driven incoming messages.
// Runs in its own goroutine; each spammer owns its own *rand.Rand so
// message selection doesn't contend with replyLoop's rng.
func spamConversation(ctx context.Context, b *bot, conversationId string, seed int64) {
	rng := rand.New(rand.NewSource(seed))
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			msg := fmt.Sprintf("%s: %s", b.name, dmReplies[rng.Intn(len(dmReplies))])
			if err := b.send("send_direct_message", map[string]string{
				"conversation_id": conversationId,
				"message":         msg,
			}); err != nil {
				log.Printf("[%s] dm spam err: %v", b.name, err)
				return
			}
		}
	}
}

// deriveCreds generates stable username + password for a given seed+idx.
// Username must match ^[a-z0-9_]{3,20}$; password >= 8 chars.
// Stable derivation means losing state.json is still recoverable via /login.
func deriveCreds(seed int64, idx int) (username, password string) {
	username = fmt.Sprintf("bot_%d_%d", idx, uint64(seed)%1_000_000)
	h := sha256.Sum256([]byte(fmt.Sprintf("walker-bot-pw:%d:%d", seed, idx)))
	password = hex.EncodeToString(h[:8]) // 16 hex chars
	return
}

type authOut struct {
	UserId   string `json:"user_id"`
	Token    string `json:"token"`
	DeviceId string `json:"device_id"`
}

func postAuth(path string, body map[string]string) (*authOut, int, error) {
	raw, _ := json.Marshal(body)
	resp, err := http.Post(*flagServer+path, "application/json", bytes.NewReader(raw))
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusCreated && resp.StatusCode != http.StatusOK {
		return nil, resp.StatusCode, fmt.Errorf("status %d", resp.StatusCode)
	}
	var out authOut
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return nil, resp.StatusCode, err
	}
	return &out, resp.StatusCode, nil
}

func loginBot(b *bot) error {
	out, _, err := postAuth("/api/v1/auth/login", map[string]string{
		"username":    b.username,
		"password":    b.password,
		"device_id":   b.deviceId,
		"device_name": b.deviceName,
	})
	if err != nil {
		return err
	}
	b.userId = out.UserId
	b.token = out.Token
	if out.DeviceId != "" {
		b.deviceId = out.DeviceId
	}
	return nil
}

func signupBot(b *bot) error {
	out, status, err := postAuth("/api/v1/auth/signup", map[string]string{
		"username":    b.username,
		"password":    b.password,
		"device_id":   b.deviceId,
		"device_name": b.deviceName,
	})
	if err != nil {
		// 409: username (or device_name) already taken — try login with same creds.
		if status == http.StatusConflict {
			if lerr := loginBot(b); lerr == nil {
				return nil
			} else {
				return fmt.Errorf("signup 409 and login failed: %w", lerr)
			}
		}
		return err
	}
	b.userId = out.UserId
	b.token = out.Token
	if out.DeviceId != "" {
		b.deviceId = out.DeviceId
	}
	return nil
}

// authenticateBot brings a bot to a valid token. Tries login first if we have
// saved creds, falls through to signup on stale/missing.
func authenticateBot(b *bot, hadSaved bool) error {
	if hadSaved {
		if err := loginBot(b); err == nil {
			return nil
		} else {
			log.Printf("[%s] login failed (%v); trying signup", b.name, err)
		}
	}
	return signupBot(b)
}

func connectBot(ctx context.Context, b *bot) error {
	u, err := url.Parse(*flagServer)
	if err != nil {
		return err
	}
	switch u.Scheme {
	case "http":
		u.Scheme = "ws"
	case "https":
		u.Scheme = "wss"
	}
	u.Path = strings.TrimRight(u.Path, "/") + "/api/v1/ws"
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer "+b.token)
	dialer := *websocket.DefaultDialer
	dialer.HandshakeTimeout = 10 * time.Second
	conn, _, err := dialer.DialContext(ctx, u.String(), hdr)
	if err != nil {
		return err
	}
	b.conn = conn
	b.inbox = make(chan envelope, 32)

	// Parse frames and forward to the bot's inbox. Overflow drops on the
	// floor — the simulator only awaits a few replies (search, availability
	// checks), everything else is fire-and-forget.
	go func() {
		defer conn.Close()
		defer close(b.inbox)
		for {
			_, raw, err := conn.ReadMessage()
			if err != nil {
				return
			}
			var env envelope
			if json.Unmarshal(raw, &env) != nil {
				continue
			}
			select {
			case b.inbox <- env:
			default:
			}
		}
	}()
	return nil
}

// waitFor pulls the next frame matching `kind`, up to timeout. Non-matching
// frames are dropped (we don't need them during setup).
func (b *bot) waitFor(kind string, timeout time.Duration) (envelope, bool) {
	deadline := time.After(timeout)
	for {
		select {
		case env, ok := <-b.inbox:
			if !ok {
				return envelope{}, false
			}
			if env.Type == kind {
				return env, true
			}
		case <-deadline:
			return envelope{}, false
		}
	}
}

var sampleLines = []string{
	"hey, what’s up? just checking in 👋",
	"good morning! how did you sleep?",
	"what are you up to right now?",
	"i’m on my way, should be there in about 10 minutes",
	"lol that actually made me laugh 😂",
	"brb, grabbing something real quick",
	"just found a really cool spot, you should check it out",
	"traffic is absolutely crazy today, moving super slow",
	"is anyone nearby or still on the way?",
	"i dropped a pin with my exact location, can you see it?",
	"my battery is getting pretty low, might go offline soon",
	"thinking about doing a quick coffee run, want anything?",
	"running about 5 minutes late, sorry about that",
	"see you soon, almost there!",
	"just walking around 🚶 trying to find the place",
	"looking at the map 🗺️ but still a bit confused where to go",
	"just got here, where are you?",
	"this place is packed, didn’t expect so many people",
	"weather is actually really nice today, perfect for a walk",
	"hey, plans changed a bit, i’ll update you in a sec",
}

// --- geo helpers ---

// Meters per degree at the given latitude. Latitude is fixed at ~111_320;
// longitude shrinks by cos(lat).
func metersPerDeg(lat float64) (latM, lonM float64) {
	latM = 111_320.0
	lonM = 111_320.0 * math.Cos(lat*3.141592653589793/180)
	return
}

// offsetMeters moves (lat,lon) by dN meters north and dE meters east.
func offsetMeters(lat, lon, dN, dE float64) (float64, float64) {
	latM, lonM := metersPerDeg(lat)
	return lat + dN/latM, lon + dE/lonM
}

// Great-circle-ish distance in meters (equirectangular; good enough for 10km).
func distMeters(lat1, lon1, lat2, lon2 float64) float64 {
	latM, lonM := metersPerDeg((lat1 + lat2) / 2)
	dLat := (lat2 - lat1) * latM
	dLon := (lon2 - lon1) * lonM
	return math.Sqrt(dLat*dLat + dLon*dLon)
}

// stepBot advances a bot along its heading by speed*dt meters, drifting
// the heading slightly each tick. If the next step would leave the disk,
// flip the heading toward the center so the bot stays in the playground.
func stepBot(b *bot, r *rand.Rand, dt time.Duration, cLat, cLon, radiusM float64) {
	// Heading drift: ±25° / tick keeps motion visibly curvy without being jittery.
	b.bearingDeg += (r.Float64()*2 - 1) * 25
	if b.bearingDeg < 0 {
		b.bearingDeg += 360
	}
	if b.bearingDeg >= 360 {
		b.bearingDeg -= 360
	}
	// Occasional speed shuffle.
	if r.Float64() < 0.1 {
		b.speedMps = 0.8 + r.Float64()*1.6
	}
	step := b.speedMps * dt.Seconds()
	rad := b.bearingDeg * 3.141592653589793 / 180
	dN := step * math.Cos(rad)
	dE := step * math.Sin(rad)
	nLat, nLon := offsetMeters(b.lat, b.lon, dN, dE)
	if distMeters(cLat, cLon, nLat, nLon) > radiusM {
		// Reflect toward center: aim back at the centroid with a little jitter.
		toCenterN := (cLat - b.lat) * 111_320.0
		_, lonM := metersPerDeg(b.lat)
		toCenterE := (cLon - b.lon) * lonM
		b.bearingDeg = math.Atan2(toCenterE, toCenterN)*180/3.141592653589793 + (r.Float64()*40 - 20)
		if b.bearingDeg < 0 {
			b.bearingDeg += 360
		}
		rad = b.bearingDeg * 3.141592653589793 / 180
		nLat, nLon = offsetMeters(b.lat, b.lon, step*math.Cos(rad), step*math.Sin(rad))
	}
	b.lat, b.lon = nLat, nLon
}

// Group ids are VARCHAR(21) server-side (nanoid-style). UUIDs don't fit.
const nanoidAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"

func nanoid21(r *rand.Rand) string {
	var b [21]byte
	for i := range b {
		b[i] = nanoidAlphabet[r.Intn(len(nanoidAlphabet))]
	}
	return string(b[:])
}

func sampleMessage(r *rand.Rand) string {
	return sampleLines[r.Intn(len(sampleLines))]
}
