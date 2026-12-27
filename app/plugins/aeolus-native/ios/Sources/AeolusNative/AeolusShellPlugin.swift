import Foundation
import MessageUI
import UIKit
import WebKit
import Capacitor

@objc(AeolusShellPlugin)
public class AeolusShellPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "AeolusShellPlugin"
    public let jsName = "AeolusShell"
    public let pluginMethods: [CAPPluginMethod] = []

    private static let handlerName = "aeolusAndroid"
    static let debugLogAddress = "aeoluswallet@protonmail.com"
    private var cover: UIView?
    private var inactive = false
    private var mediaGuard: MediaGuard?
    private var mailDelegate: MailDelegate?

    override public func load() {
        InstallGuard.run()
        DispatchQueue.main.async { [weak self] in self?.setUp() }
    }

    private func setUp() {
        guard let web = bridge?.webView else { return }
        let ucc = web.configuration.userContentController
        ucc.add(WeakHandler(self), name: Self.handlerName)
        let script = WKUserScript(source: Self.pageScript(bioAvailable: Biometric.available, bioEnabled: Biometric.enabled,
                                                            stored: WalletStore().hasWallet),
                                  injectionTime: .atDocumentStart, forMainFrameOnly: true)
        ucc.addUserScript(script)
        let layout = WKUserScript(source: Self.safeAreaScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        ucc.addUserScript(layout)
        var words: WKUserScript?
        if let n = Biometric.name {
            let w = WKUserScript(source: Self.bioWordsScript(n), injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            ucc.addUserScript(w)
            words = w
        }
        let g = MediaGuard(forwardingTo: web.uiDelegate, appScheme: bridge?.config.localURL.scheme)
        mediaGuard = g
        web.uiDelegate = g
        web.evaluateJavaScript(script.source, completionHandler: nil)
        web.evaluateJavaScript(layout.source, completionHandler: nil)
        if let words { web.evaluateJavaScript(words.source, completionHandler: nil) }

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(resignActive), name: UIApplication.willResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(becomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(captureChanged), name: UIScreen.capturedDidChangeNotification, object: nil)
        captureChanged()
    }

    private static func pageScript(bioAvailable: Bool, bioEnabled: Bool, stored: Bool) -> String {
        """
        (function(){
          if (window.Android && window.Android.__aeolus) return;
          var st = { a: \(bioAvailable), e: \(bioEnabled), s: \(stored) };
          function post(m){ try{ window.webkit.messageHandlers.\(handlerName).postMessage(m); }catch(e){} }
          window.Android = {
            __aeolus: true,
            isBiometricAvailable: function(){ return st.a; },
            isBiometricEnabled: function(){ return st.a && st.e; },
            setBiometricEnabled: function(on){ st.e = !!on; post({ cmd: 'setBiometricEnabled', on: !!on }); },
            showBiometricPrompt: function(p){ post({ cmd: 'showBiometricPrompt', purpose: p === 'send' ? 'send' : 'unlock' }); },
            sendBioSupported: function(){ return st.a; },
            needsPinUnlock: function(){ return !st.s; },
            copySensitive: function(t){ if (!t) return false; post({ cmd: 'copySensitive', text: String(t) }); return true; },
            // Deleting the wallet has removed the switch by now, a rescan has not.
            clearWalletCache: function(){
              var bg = false;
              try{ bg = localStorage.getItem('zw_bg_sync2') === '1'; }catch(e){}
              post({ cmd: 'clearWalletCache', bg: bg });
              if (!bg) try{ window.loadSyncInterval(); }catch(e){}
            },
            emailDebugLog: function(t){ post({ cmd: 'emailDebugLog', text: String(t || '') }); return true; },
            updateBalances: function(){}, updateSyncStatus: function(){}, updateTransactions: function(){}
          };
          window.AndroidSettings = { openAppSettings: function(){ post({ cmd: 'openAppSettings' }); } };
          window.__aeolusSetStored = function(s){ st.s = !!s; };
          window.__aeolusSetBio = function(a, e){ st.a = !!a; st.e = !!e; };
          post({ cmd: 'pageLoaded' });
        })();
        """
    }

    private static let safeAreaScript = """
        (function(){
          if (document.getElementById('aeolus-ios-safe-area')) return;
          var m = document.querySelector('meta[name=viewport]');
          if (m && m.content.indexOf('viewport-fit') < 0) m.content += ',viewport-fit=cover';
          var t = 'env(safe-area-inset-top)', b = 'env(safe-area-inset-bottom)';
          var s = document.createElement('style');
          s.id = 'aeolus-ios-safe-area';
          s.textContent =
            'html,body{background:#080B14}' +
            '#app{max-width:100%;max-height:none}' +
            '.page{top:' + t + ';bottom:' + b + '}' +
            '#bnav{padding-bottom:calc(8px + ' + b + ')}' +
            '#page-home,#page-history,#page-settings,#page-node,#page-swap{bottom:0;padding-bottom:calc(56px + ' + b + ')}' +
            '#send-confirm-modal{padding-top:calc(24px + ' + t + ') !important;padding-bottom:calc(24px + ' + b + ') !important}' +
            // confirm screen with the PIN pad: everything down to Cancel fits without scrolling
            '@media (max-height:880px){#send-confirm-modal{padding-top:calc(10px + ' + t + ') !important;padding-bottom:calc(10px + ' + b + ') !important}' +
            '#send-confirm-modal>div{padding:16px 22px !important}#sc-keypad{gap:8px}#sc-keypad .pk{padding:10px 0}#sc-keypad~button{margin-top:0 !important}}' +
            '@media (max-height:700px){#send-confirm-modal>div{padding:10px 22px 4px !important}#sc-sub{margin-bottom:8px !important;line-height:1.3 !important}' +
            '#sc-amt,#sc-fee-wrap,#sc-addr{margin-bottom:8px !important}#sc-addr{padding:6px 10px !important;line-height:1.35 !important}#sc-fee-wrap{padding:6px 11px !important}' +
            '#sc-dots{margin:2px 0 8px !important}#sc-keypad{gap:6px}#sc-keypad .pk{padding:6px 0}#sc-status{margin-bottom:0 !important}#page-setup-pin .pk{padding:11px 0}}' +
            '#qr-scanner-modal,#wipe-confirm-modal,#cam-perm-modal{padding-top:' + t + ' !important;padding-bottom:' + b + ' !important}';
          (document.head || document.documentElement).appendChild(s);
          function words(){
            var note = document.getElementById('bgsync-note');
            if (note) note.textContent = 'Checks every minute while Aeolus is minimized. Don\u{2019}t swipe it away: after that, iOS only wakes it now and then. Keep Background App Refresh on.';
            var up = window.updateBgSyncUI;
            if (typeof up === 'function') {
              window.updateBgSyncUI = function(){
                up();
                if (!window._bgSyncEnabled) return;
                var on = window._payAlertsOn, a = document.getElementById('bgsync-sub'), b = document.getElementById('payalerts-sub');
                if (a) a.textContent = on ? 'Checks for payments with the screen off · notifies you' : 'Paused while Payment Alerts is off';
                if (b && !on) b.textContent = 'Off · nothing is checked in the background';
              };
              window.updateBgSyncUI();
            }
            var steps = document.querySelectorAll('#cam-perm-modal b');
            if (steps.length === 4) {
              var li = function(n, h){ return '<span style="color:var(--accent);font-weight:700">' + n + '.</span> ' + h; };
              var bold = function(x){ return '<b style="color:var(--light)">' + x + '</b>'; };
              steps[0].parentNode.innerHTML = li(1, 'Tap ' + bold('Open Settings') + ' below<br>') +
                li(2, 'Turn on ' + bold('Camera') + '<br>') + li(3, 'Come back to Aeolus');
            }
          }
          if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', words); else words();
        })();
        """

    private static func bioWordsScript(_ name: String) -> String {
        """
        (function(){
          if (window.__aeolusBioWords || !document.body) return;
          window.__aeolusBioWords = 1;
          var N = '\(name)';
          function fix(s){
            return s.replace(/Fingerprints changed on this phone/g, N + ' changed on this iPhone')
                    .replace(/the fingerprint/g, N).replace(/Fingerprint/g, N).replace(/fingerprint/g, N);
          }
          function walk(n){
            if (n.nodeType === 3) {
              var p = n.parentNode && n.parentNode.tagName, t = n.nodeValue;
              if (p === 'SCRIPT' || p === 'STYLE') return;
              if (t && t.indexOf('ingerprint') >= 0) { var f = fix(t); if (f !== t) n.nodeValue = f; }
              return;
            }
            if (n.nodeType !== 1) return;
            var g = n.tagName;
            if (g === 'SCRIPT' || g === 'STYLE' || g === 'INPUT' || g === 'TEXTAREA') return;
            if (n.title && n.title.indexOf('ingerprint') >= 0) n.title = fix(n.title);
            for (var c = n.firstChild; c; c = c.nextSibling) walk(c);
          }
          walk(document.body);
          function icon(){
            var ico = document.querySelector('#sc-bio svg');
            if (ico && N === 'Face ID') ico.innerHTML = '<path d="M4 8V6a2 2 0 0 1 2-2h2M16 4h2a2 2 0 0 1 2 2v2M20 16v2a2 2 0 0 1-2 2h-2M8 20H6a2 2 0 0 1-2-2v-2"/>' +
              '<path d="M9 9v1M15 9v1M12 9v4h-1M9 15.5c1.8 1.4 4.2 1.4 6 0"/>';
          }
          icon();
          document.addEventListener('DOMContentLoaded', icon);
          new MutationObserver(function(ms){
            ms.forEach(function(m){
              if (m.type === 'characterData') walk(m.target);
              else for (var i = 0; i < m.addedNodes.length; i++) walk(m.addedNodes[i]);
            });
          }).observe(document.body, { childList: true, subtree: true, characterData: true });
        })();
        """
    }

    fileprivate func handle(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == bridge?.config.localURL.scheme,
              let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else { return }
        switch cmd {
        case "pageLoaded":
            // The script's own values date from the app start; the page may have been reloaded since.
            refreshBio()
            bridge?.webView?.evaluateJavaScript(
                "try{window.__aeolusSetStored(\(WalletStore().hasWallet))}catch(e){}", completionHandler: nil)
        case "setBiometricEnabled":
            Biometric.setEnabled((body["on"] as? Bool) ?? false)
            refreshBio()
        case "showBiometricPrompt":
            let send = (body["purpose"] as? String) == "send"
            Biometric.prompt(reason: send ? "Confirm send" : "Unlock Aeolus") { [weak self] outcome in
                switch outcome {
                case .ok:
                    if send { NativeAuth.armBioGrant() }
                    self?.bioResult(true, nil)
                case .failed: self?.bioResult(false, nil)
                case .cancelled: self?.bioResult(false, send ? "cancel" : nil)
                case .invalidated:
                    self?.refreshBio()
                    self?.bioResult(false, "invalidated")
                }
            }
        case "copySensitive":
            if let t = body["text"] as? String, !t.isEmpty {
                UIPasteboard.general.setItems([["public.utf8-plain-text": t]],
                                              options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
            }
        case "clearWalletCache":
            let keep = (body["bg"] as? Bool) == true && BgState.enabled, alerts = BgState.alerts
            ZephyrWalletPlugin.wipeFromNative()
            if keep { AeolusBackground.resume(alerts: alerts) }
        case "emailDebugLog":
            emailDebugLog((body["text"] as? String) ?? "")
        case "openAppSettings":
            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
        default:
            break
        }
    }

    private func emailDebugLog(_ text: String) {
        let log = text.count > 200_000 ? String(text.suffix(200_000)) : text
        guard let vc = bridge?.viewController else { return }
        let subject = "Aeolus Wallet debug log"
        if MFMailComposeViewController.canSendMail() {
            let m = MFMailComposeViewController()
            let d = MailDelegate()
            mailDelegate = d
            m.mailComposeDelegate = d
            m.setToRecipients([Self.debugLogAddress])
            m.setSubject(subject)
            m.setMessageBody(log, isHTML: false)
            vc.present(m, animated: true)
            return
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Aeolus-debug-log.txt")
        do {
            try Data(log.utf8).write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            return
        }
        let share = UIActivityViewController(activityItems: [DebugLogItem(file: file, subject: subject)],
                                             applicationActivities: nil)
        share.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: file) }
        share.popoverPresentationController?.sourceView = vc.view
        vc.present(share, animated: true)
    }

    private func bioResult(_ ok: Bool, _ reason: String?) {
        let arg = reason.map { ",'\($0)'" } ?? ""
        bridge?.webView?.evaluateJavaScript("try{window._onBioResult(\(ok)\(arg))}catch(e){}", completionHandler: nil)
    }

    private func refreshBio() {
        bridge?.webView?.evaluateJavaScript(
            "try{window.__aeolusSetBio(\(Biometric.available),\(Biometric.enabled))}catch(e){}", completionHandler: nil)
    }

    @objc private func resignActive() { inactive = true; updateCover() }
    /// Face ID may have been allowed or blocked in iOS Settings meanwhile.
    @objc private func becomeActive() { inactive = false; updateCover(); refreshBio() }
    @objc private func captureChanged() { updateCover() }

    private func updateCover() {
        guard let window = bridge?.viewController?.view.window else { return }
        let captured = window.windowScene?.screen.isCaptured ?? UIScreen.main.isCaptured
        if inactive || captured {
            if cover == nil {
                let v = UIView(frame: window.bounds)
                v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                v.backgroundColor = .black
                let label = UILabel()
                label.text = "Aeolus"
                label.textColor = .white
                label.font = .systemFont(ofSize: 28, weight: .semibold)
                label.translatesAutoresizingMaskIntoConstraints = false
                v.addSubview(label)
                NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: v.centerXAnchor),
                                             label.centerYAnchor.constraint(equalTo: v.centerYAnchor)])
                window.addSubview(v)
                cover = v
            }
        } else {
            cover?.removeFromSuperview()
            cover = nil
        }
    }
}

private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: AeolusShellPlugin?
    init(_ t: AeolusShellPlugin) { target = t }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.handle(message)
    }
}

private final class MediaGuard: NSObject, WKUIDelegate {
    private weak var next: WKUIDelegate?
    private let appScheme: String?

    init(forwardingTo next: WKUIDelegate?, appScheme: String?) {
        self.next = next
        self.appScheme = appScheme
    }

    @available(iOS 15.0, *)
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let ownPage = frame.isMainFrame && origin.protocol == appScheme
        decisionHandler(ownPage && type == .camera ? .grant : .deny)
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (next?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if super.responds(to: aSelector) { return nil }
        return next
    }
}

private final class MailDelegate: NSObject, MFMailComposeViewControllerDelegate {
    func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult,
                               error: Error?) {
        controller.dismiss(animated: true)
    }
}

private final class DebugLogItem: NSObject, UIActivityItemSource {
    let file: URL
    let subject: String
    init(file: URL, subject: String) { self.file = file; self.subject = subject }
    func activityViewControllerPlaceholderItem(_ c: UIActivityViewController) -> Any { file }
    func activityViewController(_ c: UIActivityViewController, itemForActivityType t: UIActivity.ActivityType?) -> Any? { file }
    func activityViewController(_ c: UIActivityViewController, subjectForActivityType t: UIActivity.ActivityType?) -> String { subject }
}
