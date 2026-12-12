import SwiftUI

struct StudioFeedbackView: View {
    @ObservedObject var studio: StudioModel

    var body: some View {
        Group {
            if let error = studio.errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Spacer()
                    Button("닫기") { studio.errorMessage = nil }.disabled(studio.app.isFixture)
                }.foregroundStyle(Theme.error).padding(12).background(Theme.errorSurface)
            }
            if studio.busy && (studio.recordingID == nil || studio.isFinalizing) {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(studio.progress).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("취소", action: studio.cancel).disabled(studio.app.isFixture)
                }.foregroundStyle(Theme.ink).padding(12).background(Theme.surface)
            }
        }.font(.system(size: 14))
    }
}
