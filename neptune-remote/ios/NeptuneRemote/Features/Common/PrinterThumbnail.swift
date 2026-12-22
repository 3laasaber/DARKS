import SwiftUI

/// A picture stored on the printer itself: the thumbnail inside a G-code file.
///
/// `AsyncImage` cannot send a header, so on a Moonraker that asks for an API
/// key every one of these came back 401 and drew as "no picture".
struct PrinterThumbnail<Placeholder: View>: View {
    let url: URL?
    @ViewBuilder var placeholder: Placeholder

    @EnvironmentObject private var settings: AppSettings
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                placeholder
            }
        }
        .task(id: url) {
            image = nil
            guard let url else { return }
            image = await PrinterThumbnailLoader.load(url, apiKey: settings.moonrakerAPIKey)
        }
    }
}

enum PrinterThumbnailLoader {
    private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 120
        return cache
    }()

    static func request(_ url: URL, apiKey: String) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 15)
        if !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key") }
        return request
    }

    static func load(_ url: URL, apiKey: String) async -> UIImage? {
        if let known = cache.object(forKey: url as NSURL) { return known }
        guard let (data, response) = try? await URLSession.shared.data(for: request(url, apiKey: apiKey)),
              (response as? HTTPURLResponse).map({ $0.statusCode == 200 }) ?? true,
              let image = UIImage(data: data)
        else { return nil }
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}
