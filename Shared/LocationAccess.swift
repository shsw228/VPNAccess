import CoreLocation

/// 位置情報の許可。答えを受け取るまでは分からない。
enum LocationState: String, Codable {
    case unknown
    case authorized
    case denied
}

/// 作ったばかりの CLLocationManager は許可の状態をまだ受け取っておらず、未許可と答えることがある。
/// 1 つを使い回し、デリゲートで受け取った状態を使う。
@MainActor
final class LocationAccess: NSObject, CLLocationManagerDelegate {
    static let shared = LocationAccess()
    static let didChange = Notification.Name("LocationAccessDidChange")

    private let manager = CLLocationManager()
    private var status: CLAuthorizationStatus?

    var state: LocationState {
        switch status {
        case nil: .unknown
        case .authorizedAlways?: .authorized
        default: .denied
        }
    }

    private override init() {
        super.init()
        manager.delegate = self
    }

    /// 確認を出せるのは画面を持つアプリ本体だけ。常駐プロセスと拡張からは出せない。
    func requestIfNeeded() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
    }

    func waitUntilKnown() async {
        await wait(upTo: .seconds(2)) { $0 != nil }
        // 常駐プロセスでは、デリゲートに答えが届かないことがある。待ち切ったら今の値を使い、次からは待たない。
        if status == nil {
            status = manager.authorizationStatus
        }
    }

    /// 確認を出したあと、答えが出るまで待つ。
    func waitUntilDecided() async {
        await wait(upTo: .seconds(30)) { $0 != nil && $0 != .notDetermined }
    }

    /// 答えが届いた知らせ（`didChange`）を待つ。上限を過ぎたら諦める。
    private func wait(upTo timeout: Duration, until done: @escaping @Sendable (CLAuthorizationStatus?) -> Bool) async {
        guard !done(status) else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                for await _ in NotificationCenter.default.notifications(named: LocationAccess.didChange) {
                    if done(LocationAccess.shared.status) { return }
                }
            }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.status = status
            NotificationCenter.default.post(name: Self.didChange, object: nil)
            // 許可した直後は位置を一度取らないと SSID が返らないことがある。
            if status == .authorizedAlways {
                self.manager.requestLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
