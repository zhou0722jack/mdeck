// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

@main
struct NativeGuestApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                LinuxArm64Diagnostic()
            }
        }
    }
}
