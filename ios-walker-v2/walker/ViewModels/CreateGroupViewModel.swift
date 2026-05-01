import Foundation
import Combine

final class CreateGroupViewModel: ObservableObject {
    @Published var name: String = ""
    @Published var description: String = ""
    @Published var isPublic: Bool = false
    @Published var publicId: String = ""
    @Published var publicIdAvailable: Bool = false
    @Published var isCheckingPublicId: Bool = false

    private let messageSender: MessageSender
    private var cancellables = Set<AnyCancellable>()

    var isValid: Bool {
        let nameOk = !name.trimmingCharacters(in: .whitespaces).isEmpty && name.count <= 128
        if isPublic {
            let pidOk = publicId.count >= 5 && publicId.count <= 32 && !publicId.contains(" ")
            return nameOk && pidOk && publicIdAvailable
        }
        return nameOk
    }

    init(messageSender: MessageSender) {
        self.messageSender = messageSender

        $publicId
            .debounce(for: .seconds(AppConfig.publicIdDebounceInterval), scheduler: RunLoop.main)
            .removeDuplicates()
            .filter { $0.count >= 5 }
            .sink { [weak self] pid in
                self?.isCheckingPublicId = true
                self?.messageSender.checkPublicIdAvailability(publicId: pid)
            }
            .store(in: &cancellables)
    }

    func createGroup() {
        let id = NanoID.generate()
        let desc = description.isEmpty ? nil : description
        let pid = isPublic ? publicId : nil

        messageSender.createGroup(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            isPublic: isPublic,
            publicId: pid,
            description: desc
        )
    }
}
