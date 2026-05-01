import Foundation

enum NanoID {
    private static let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789~_"

    static func generate(size: Int = 21) -> String {
        String((0..<size).map { _ in alphabet.randomElement()! })
    }
}
