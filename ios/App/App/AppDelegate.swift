import UIKit
import WebKit
import AVFoundation
import Capacitor

/// Native iOS audio engine (AVAudioEngine for SFX + AVAudioPlayer for looping music).
/// Replaces WebKit Web Audio inside WKWebView, which randomly drops or stalls sound
/// on recent iOS versions after interruptions or rapid decoding. Stays in `.ambient`
/// so the silent switch mutes the game and other apps' music keeps playing.
final class NativeAudio: NSObject, WKScriptMessageHandler {
    static let shared = NativeAudio()

    private let engine = AVAudioEngine()
    private let canonicalFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    private var voices: [(player: AVAudioPlayerNode, speed: AVAudioUnitVarispeed)] = []
    private var voiceIndex = 0
    private var buffers: [String: AVAudioPCMBuffer] = [:]
    private var loading = Set<String>()
    private let loadQueue = DispatchQueue(label: "nativeAudio.load", qos: .userInitiated)

    private var musicPlayer: AVAudioPlayer?
    private var musicName: String?
    private var musicVolume: Float = 0.35
    private var musicWanted = false
    private var musicStopToken = 0
    private var engineReady = false
    private var active = true

    private override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleInterruption(_:)),
                       name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleRouteChange(_:)),
                       name: AVAudioSession.routeChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleConfigChange(_:)),
                       name: Notification.Name.AVAudioEngineConfigurationChange, object: engine)
        nc.addObserver(self, selector: #selector(handleWillResignActive),
                       name: UIApplication.willResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleDidBecomeActive),
                       name: UIApplication.didBecomeActiveNotification, object: nil)
        configureSession()
    }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func setupEngineIfNeeded() {
        guard !engineReady else { return }
        for _ in 0..<12 {
            let player = AVAudioPlayerNode()
            let speed = AVAudioUnitVarispeed()
            engine.attach(player)
            engine.attach(speed)
            engine.connect(player, to: speed, format: canonicalFormat)
            engine.connect(speed, to: engine.mainMixerNode, format: canonicalFormat)
            voices.append((player: player, speed: speed))
        }
        engineReady = true
    }

    private func ensureEngineRunning() -> Bool {
        guard active else { return false }
        configureSession()
        setupEngineIfNeeded()
        if !engine.isRunning {
            do {
                engine.prepare()
                try engine.start()
            } catch {
                return false
            }
        }
        return true
    }

    private func audioURL(for name: String) -> URL? {
        return Bundle.main.url(forResource: name, withExtension: "m4a", subdirectory: "public/audio-m4a")
            ?? Bundle.main.url(forResource: name, withExtension: "m4a")
    }

    private func decodeBuffer(name: String) -> AVAudioPCMBuffer? {
        guard let fileURL = audioURL(for: name),
              let file = try? AVAudioFile(forReading: fileURL) else { return nil }
        let srcFormat = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0,
              let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else { return nil }
        do {
            try file.read(into: srcBuf)
        } catch {
            return nil
        }
        if srcFormat.sampleRate == canonicalFormat.sampleRate &&
           srcFormat.channelCount == canonicalFormat.channelCount &&
           srcFormat.commonFormat == canonicalFormat.commonFormat &&
           srcFormat.isInterleaved == canonicalFormat.isInterleaved {
            return srcBuf
        }
        guard let converter = AVAudioConverter(from: srcFormat, to: canonicalFormat) else { return nil }
        let ratio = canonicalFormat.sampleRate / srcFormat.sampleRate
        let outCap = AVAudioFrameCount(ceil(Double(srcBuf.frameLength) * ratio)) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: canonicalFormat, frameCapacity: outCap) else { return nil }
        var provided = false
        var err: NSError?
        let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
            if provided {
                outStatus.pointee = .endOfStream
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return srcBuf
        }
        if status == .error || err != nil || outBuf.frameLength == 0 {
            return nil
        }
        return outBuf
    }

    private func preload(names: [String]) {
        let toLoad = names.filter { buffers[$0] == nil && !loading.contains($0) }
        guard !toLoad.isEmpty else { return }
        for n in toLoad { loading.insert(n) }
        loadQueue.async { [weak self] in
            guard let self = self else { return }
            for name in toLoad {
                let decoded = self.decodeBuffer(name: name)
                DispatchQueue.main.async {
                    self.loading.remove(name)
                    if let buf = decoded {
                        self.buffers[name] = buf
                    }
                }
            }
        }
    }

    private func play(name: String, vol: Float, rate: Float, delay: Double) {
        let fire: () -> Void = { [weak self] in
            guard let self = self, self.active else { return }
            let playBuf: (AVAudioPCMBuffer) -> Void = { buf in
                guard self.ensureEngineRunning(), !self.voices.isEmpty else { return }
                let voice = self.voices[self.voiceIndex % self.voices.count]
                self.voiceIndex = (self.voiceIndex + 1) % self.voices.count
                voice.player.stop()
                voice.speed.rate = max(0.25, min(4.0, rate))
                voice.player.volume = max(0.0, min(1.0, vol))
                voice.player.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
                voice.player.play()
            }
            if let buf = self.buffers[name] {
                playBuf(buf)
            } else {
                self.loadQueue.async {
                    let decoded = self.decodeBuffer(name: name)
                    DispatchQueue.main.async {
                        self.loading.remove(name)
                        if let buf = decoded {
                            self.buffers[name] = buf
                            playBuf(buf)
                        }
                    }
                }
            }
        }
        if delay > 0.001 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: fire)
        } else {
            fire()
        }
    }

    private func musicStart(name: String, vol: Float, fade: Double) {
        musicWanted = true
        musicVolume = max(0.0, min(1.0, vol))
        musicStopToken += 1
        if let cur = musicPlayer, musicName == name {
            if active {
                configureSession()
                if !cur.isPlaying { cur.play() }
                cur.setVolume(musicVolume, fadeDuration: fade)
            }
            return
        }
        musicPlayer?.stop()
        musicPlayer = nil
        musicName = name
        guard let fileURL = audioURL(for: name),
              let player = try? AVAudioPlayer(contentsOf: fileURL) else { return }
        player.numberOfLoops = -1
        player.volume = 0
        player.prepareToPlay()
        musicPlayer = player
        if active {
            configureSession()
            player.play()
            player.setVolume(musicVolume, fadeDuration: fade)
        }
    }

    private func musicStop(fade: Double) {
        musicWanted = false
        musicName = nil
        guard let player = musicPlayer else { return }
        musicPlayer = nil
        musicStopToken += 1
        let token = musicStopToken
        if fade > 0.01 && player.isPlaying {
            player.setVolume(0, fadeDuration: fade)
            DispatchQueue.main.asyncAfter(deadline: .now() + fade + 0.05) { [weak self] in
                player.stop()
                _ = self?.musicStopToken == token
            }
        } else {
            player.stop()
        }
    }

    @objc private func handleWillResignActive() {
        active = false
        musicPlayer?.pause()
        if engine.isRunning { engine.pause() }
    }

    @objc private func handleDidBecomeActive() {
        active = true
        configureSession()
        if engineReady { _ = ensureEngineRunning() }
        if musicWanted, let p = musicPlayer {
            if !p.isPlaying { p.play() }
            p.setVolume(musicVolume, fadeDuration: 0.3)
        }
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        DispatchQueue.main.async {
            if type == .began {
                self.musicPlayer?.pause()
                if self.engine.isRunning { self.engine.pause() }
            } else if type == .ended && self.active {
                self.configureSession()
                if self.engineReady { _ = self.ensureEngineRunning() }
                if self.musicWanted, let p = self.musicPlayer {
                    p.play()
                    p.setVolume(self.musicVolume, fadeDuration: 0.3)
                }
            }
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        DispatchQueue.main.async {
            guard self.active else { return }
            if self.engineReady && !self.engine.isRunning { _ = self.ensureEngineRunning() }
            if self.musicWanted, let p = self.musicPlayer, !p.isPlaying { p.play() }
        }
    }

    @objc private func handleConfigChange(_ note: Notification) {
        DispatchQueue.main.async {
            guard self.active, self.engineReady else { return }
            _ = self.ensureEngineRunning()
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let cmd = body["cmd"] as? String else { return }
        switch cmd {
        case "preload":
            if let names = body["names"] as? [String] { preload(names: names) }
        case "play":
            if let name = body["name"] as? String {
                let vol = Float((body["vol"] as? NSNumber)?.doubleValue ?? 0.7)
                let rate = Float((body["rate"] as? NSNumber)?.doubleValue ?? 1.0)
                let delay = (body["at"] as? NSNumber)?.doubleValue ?? 0.0
                play(name: name, vol: vol, rate: rate, delay: delay)
            }
        case "musicStart":
            if let name = body["name"] as? String {
                let vol = Float((body["vol"] as? NSNumber)?.doubleValue ?? 0.35)
                let fade = (body["fade"] as? NSNumber)?.doubleValue ?? 2.5
                musicStart(name: name, vol: vol, fade: fade)
            }
        case "musicStop":
            let fade = (body["fade"] as? NSNumber)?.doubleValue ?? 0.6
            musicStop(fade: fade)
        case "suspend":
            handleWillResignActive()
        case "resume":
            handleDidBecomeActive()
        default:
            break
        }
    }
}

class GameViewController: CAPBridgeViewController {
    override func webViewConfiguration(for instanceConfiguration: InstanceConfiguration) -> WKWebViewConfiguration {
        let config = super.webViewConfiguration(for: instanceConfiguration)
        config.userContentController.add(NativeAudio.shared, name: "nativeAudio")
        return config
    }
}

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Override point for customization after application launch.
        return true
    }

    func applicationWillResignActive(_ application: UIApplication) {
        // Sent when the application is about to move from active to inactive state. This can occur for certain types of temporary interruptions (such as an incoming phone call or SMS message) or when the user quits the application and it begins the transition to the background state.
        // Use this method to pause ongoing tasks, disable timers, and invalidate graphics rendering callbacks. Games should use this method to pause the game.
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        // Use this method to release shared resources, save user data, invalidate timers, and store enough application state information to restore your application to its current state in case it is terminated later.
        // If your application supports background execution, this method is called instead of applicationWillTerminate: when the user quits.
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        // Called as part of the transition from the background to the active state; here you can undo many of the changes made on entering the background.
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        // Restart any tasks that were paused (or not yet started) while the application was inactive. If the application was previously in the background, optionally refresh the user interface.
    }

    func applicationWillTerminate(_ application: UIApplication) {
        // Called when the application is about to terminate. Save data if appropriate. See also applicationDidEnterBackground:.
    }

    func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        // Called when the app was launched with a url. Feel free to add additional processing here,
        // but if you want the App API to support tracking app url opens, make sure to keep this call
        return ApplicationDelegateProxy.shared.application(app, open: url, options: options)
    }

    func application(_ application: UIApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void) -> Bool {
        // Called when the app was launched with an activity, including Universal Links.
        // Feel free to add additional processing here, but if you want the App API to support
        // tracking app url opens, make sure to keep this call
        return ApplicationDelegateProxy.shared.application(application, continue: userActivity, restorationHandler: restorationHandler)
    }

}

// The scene life cycle is required for apps built with the iOS 27 SDK: without it iOS
// ends the app at launch. The window comes from Main.storyboard (see Info.plist,
// UIApplicationSceneManifest); links that open the app are handed to Capacitor as before.
class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        for context in URLContexts {
            _ = ApplicationDelegateProxy.shared.application(UIApplication.shared, open: context.url, options: [:])
        }
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        _ = ApplicationDelegateProxy.shared.application(UIApplication.shared, continue: userActivity, restorationHandler: { _ in })
    }

}
