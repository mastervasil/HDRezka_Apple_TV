import SwiftUI

/// A newer version is out: what is new is on its page, for a phone's camera, since Apple TV has no browser.
struct UpdateView: View {
    let release: UpdateCheck.Release

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 34) {
            Text("Вышла REZKA \(release.version)")
                .font(.title2.bold())
            QRCodeImage(url: release.page, side: 320)
            Text("У вас \(UpdateCheck.currentVersion). Наведите камеру телефона на код, чтобы прочитать, что нового. Обновление ставится так же, как в первый раз: через Xcode или файлом .ipa. Вход и Итоги сохранятся.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 900)
            Text(verbatim: release.page.absoluteString)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Button("Готово") { dismiss() }
        }
        .padding(60)
        .frame(width: 1200)
    }
}
