import SwiftUI
import UIKit

struct PrintFileThumbnailView: View {
    let thumbnailData: Data?

    var body: some View {
        ZStack {
            Color(.secondarySystemBackground)

            if let thumbnailData,
               let image = UIImage(data: thumbnailData)
            {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "cube.transparent")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .clipShape(.rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(.quaternary, lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}
