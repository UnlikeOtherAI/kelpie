import Foundation

struct AddressCompletion {
    let url: String
    let suffix: String

    init?(input: String, url: String?) {
        guard !input.isEmpty, let url else { return nil }
        var candidates = [url]
        if !input.contains("://"), let scheme = url.range(of: "://") {
            let address = String(url[scheme.upperBound...])
            candidates.insert(address, at: 0)
            if address.lowercased().hasPrefix("www.") {
                candidates.insert(String(address.dropFirst(4)), at: 0)
            }
        }
        guard let display = candidates.first(where: {
            $0.count > input.count && $0.lowercased().hasPrefix(input.lowercased())
        }) else { return nil }
        self.url = url
        suffix = String(display.dropFirst(input.count))
    }
}
