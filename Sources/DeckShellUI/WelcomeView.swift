import DeckShellCore
import SwiftUI

/// Shown when no tab is open: the mark and the name, nothing else.
struct WelcomeView: View {
    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [DeckShellTheme.accent.opacity(0.95), DeckShellTheme.accent.opacity(0.6)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 88, height: 88)
                    .shadow(color: DeckShellTheme.accent.opacity(0.28), radius: 18, y: 8)
                Image(systemName: "terminal.fill")
                    .font(.system(size: 38, weight: .medium))
                    .foregroundStyle(.white)
            }
            Text("DeckShell")
                .font(.system(size: 30, weight: .bold, design: .rounded))
            Text("SSH, SFTP, FTP and RDP in one window")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
