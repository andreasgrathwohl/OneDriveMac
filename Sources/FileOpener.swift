import AppKit

/// Entscheidet pro Datei: online über die Office-URI (AutoSpeichern) oder lokal in Office öffnen.
@MainActor
enum FileOpener {
    static func open(_ file: URL, forceLocal: Bool) async {
        Log.info("Öffnen angefordert: \(file.path)")
        guard let app = OfficeApp.forExtension(file.pathExtension) else {
            Log.error("Kein Office-Dateityp: \(file.pathExtension)")
            return
        }

        if forceLocal || !Settings.enabled || file.lastPathComponent.hasPrefix("~$") {
            Log.info("Lokal öffnen (erzwungen/deaktiviert)")
            openLocally(file, app)
            return
        }

        if Outage.shared.isActive {
            Log.info("Störungsbetrieb – „\(file.lastPathComponent)“ wird lokal geöffnet")
            openLocally(file, app)
            return
        }

        guard let resolved = PathResolver.resolve(file, roots: PathResolver.allRoots()) else {
            Log.info("Keine Online-Adresse bekannt (nicht in OneDrive oder Sonderzeichen im Namen) → lokal")
            openLocally(file, app)
            return
        }
        let web = cloudAddress(resolved.url)
        let root = resolved.root
        if web != resolved.url {
            Log.info("Datei- oder Ordnername enthält Komma – Adresse mit unkodiertem Komma")
        }
        if !Connectivity.shared.isOnline {
            Log.info("Offline – „\(file.lastPathComponent)“ wird lokal geöffnet (AutoSpeichern braucht eine Internetverbindung)")
            openLocally(file, app)
            return
        }
        if root.isGuess && !Settings.useGuessedMappings {
            Log.info("Zuordnung für \(root.localPath) ist nur geschätzt (\(root.source)) → lokal. "
                + "Für AutoSpeichern bitte manuell zuordnen. Vermutete Adresse: \(web)")
            openLocally(file, app)
            return
        }

        while true {
            var state = SyncStatus.current(file)
            if state == .pending {
                // Eigenes Fenster je Öffnen: Ein Klick gilt nur für diese Datei, nicht für ein zweites wartendes Öffnen.
                let waitingPanel = WaitingPanel()
                waitingPanel.show("OneDrive lädt „\(file.lastPathComponent)“ noch hoch …",
                                  buttons: [.local, .cancel], localTitle: "Ohne AutoSpeichern öffnen")
                state = await SyncStatus.waitForUpload(file, timeout: Settings.syncWaitSeconds,
                                                       stop: { waitingPanel.choice != nil })
                waitingPanel.hide()
                switch waitingPanel.choice {
                case .local?:
                    Log.info("Ohne AutoSpeichern öffnen gewählt, Upload noch nicht fertig – „\(file.lastPathComponent)“ wird lokal geöffnet")
                    openLocally(file, app)
                    return
                case .cancel?:
                    Log.info("Öffnen abgebrochen: „\(file.lastPathComponent)“ (Warten auf Upload)")
                    return
                case nil:
                    break
                }
            }
            Log.info("Sync-Status: \(state.rawValue)")

            switch state {
            case .synced, .unknown:
                await launchCloud(web, app: app, fallback: file)
                return
            case .pending, .conflict:
                switch askWhatToDo(file, conflict: state == .conflict) {
                case .local: openLocally(file, app); return
                case .online: await launchCloud(web, app: app, fallback: file); return
                case .wait: continue
                case .cancel: return
                }
            }
        }
    }

    /// Word für Mac öffnet kein Dokument, dessen Adresse ein kodiertes Komma (`%2C`) enthält – in allen
    /// Rückmeldungen mit Komma im Namen schlug das Öffnen fehl. Im Pfad ist „,“ erlaubt (RFC 3986, sub-delims)
    /// und bleibt deshalb unkodiert. Beispiel: `…/Max%2C%20Mustermann.docx` → `…/Max,%20Mustermann.docx`.
    static func cloudAddress(_ webURL: String) -> String {
        webURL.replacingOccurrences(of: "%2C", with: ",", options: .caseInsensitive)
    }

    /// Nach so vielen Sekunden ohne offenes Dokument wird die Adresse einmal erneut an Word übergeben.
    private static let verifyRetryAfter: TimeInterval = 20
    /// Nach so vielen Sekunden (Uhrzeit ohne Ruhezustand, nicht Anzahl Runden) gibt `verifyOpened` bei Word auf
    /// und öffnet lokal.
    private static let verifyGiveUpAfter: TimeInterval = 60
    /// PowerPoint/Excel: kein automatischer Rückfall – das Fenster bleibt höchstens so lange, dann endet die Kontrolle.
    private static let verifyPanelMaxAfter: TimeInterval = 300
    /// Dauert ein Warteschritt so viel länger als vorgesehen, schlief der Mac: Die Frist wird um die Lücke verlängert.
    private static let verifySleepGap: TimeInterval = 10
    /// Die Sperre läuft so viel länger als die Kontrolle, damit sie nie vor deren Ende abläuft.
    private static let wordBusyMargin: TimeInterval = 10

    /// Solange Word noch ein zuvor übergebenes Cloud-Dokument lädt, verwirft es weitere Adressen.
    /// Bis dahin (Übergabe plus Kontrolle in `verifyOpened`, die die Sperre bis zu ihrer Frist + 10 s verlängert)
    /// wird mit der nächsten Übergabe gewartet.
    private static var wordBusyUntil: Date?
    /// Gehört die Sperre noch zu dieser Übergabe? Eine späte Kontrolle darf nicht die Sperre des nächsten Dokuments aufheben.
    private static var wordBusyToken: UUID?

    static func launchCloud(_ webURL: String, app: OfficeApp, fallback file: URL) async {
        // Beim Kaltstart verwirft Office eine zu früh zugestellte URL: erst starten, dann übergeben.
        // Abgebrochen: zurück, bevor die Word-Sperre gesetzt wird – sonst warten weitere Dokumente unnötig.
        guard await ensureRunning(app) else {
            Log.info("Öffnen abgebrochen: „\(file.lastPathComponent)“ (Start von \(app.displayName))")
            return
        }
        if app == .word {
            if let until = wordBusyUntil, until > Date() {
                Log.info("Word lädt noch ein anderes Dokument – „\(file.lastPathComponent)“ wartet")
            }
            while let until = wordBusyUntil, until > Date() {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        // Während des Wartens (Start der App, Word-Sperre) kann der Störungsbetrieb begonnen haben – dann nicht
        // mehr online übergeben. Vor dem Setzen der Word-Sperre, damit keine Sperre hängen bleibt.
        if Outage.shared.isActive {
            Log.info("Störungsbetrieb – „\(file.lastPathComponent)“ wird lokal geöffnet")
            openLocally(file, app)
            return
        }
        if app == .word {
            wordBusyUntil = Date().addingTimeInterval(verifyGiveUpAfter + wordBusyMargin)
            wordBusyToken = UUID()
        }
        guard await handOver(webURL, app: app) else {
            if app == .word { wordBusyUntil = nil }
            openLocally(file, app)
            return
        }
        AppState.recordOpen(file, online: true)
        SaveMonitor.shared.noteOpened(file)
        let token = app == .word ? wordBusyToken : nil
        Task { await verifyOpened(file, app: app, webURL: webURL, token: token) }
    }

    /// Übergibt die Online-Adresse auf dem eingestellten Weg an Office.
    private static func handOver(_ webURL: String, app: OfficeApp) async -> Bool {
        let uri = officeURI(app, webURL)
        let method = Settings.openMethod
        Log.info("Öffne online (\(method.title)): \(method == .webURL ? webURL : uri)")
        switch method {
        case .officeURI: return await openWithLaunchServices(uri)
        case .appleEvent: return sendGetURL(uri, to: app)
        case .webURL: return await openWebURL(webURL, with: app)
        }
    }

    /// Liefert die Namen der offenen Dokumente der App, je Zeile einer – als ganze Liste („name of documents“),
    /// wie `OfficeIntegration.listScript`; ein Durchzählen in der Office-App scheitert in Word mit −1708.
    private static func documentNamesScript(_ app: OfficeApp) -> String {
        let collection: String
        switch app {
        case .word: collection = "documents"
        case .excel: collection = "workbooks"
        case .powerpoint: collection = "presentations"
        }
        return """
        if application id "\(app.bundleID)" is not running then return ""
        set docNames to {}
        with timeout of 5 seconds
          tell application id "\(app.bundleID)" to set docNames to name of \(collection)
        end timeout
        -- Ohne offenes Dokument liefern Word und Excel „missing value“ statt einer leeren Liste.
        if docNames is missing value then return ""
        set AppleScript's text item delimiters to linefeed
        return docNames as text
        """
    }

    /// Ab so vielen Sekunden ohne offenes Dokument erscheint das Fenster „öffnet ungewöhnlich lange“.
    private static let verifyPanelAfter: TimeInterval = 15

    /// Prüft, ob Office das Dokument wirklich geöffnet hat. Nach 15 s ohne Dokument erscheint ein Fenster mit
    /// „Lokal öffnen“ (lokal öffnen und Störungsbetrieb auslösen) und „Abbrechen“ (nur die Kontrolle beenden).
    /// Nur bei Word wird die Adresse nach 20 s einmal erneut übergeben. Nach 60 s ohne Klick (nur Word): eine
    /// letzte Abfrage, dann Fehler melden (mit der erzeugten Adresse), die Datei lokal öffnen, damit sie wenigstens
    /// ohne AutoSpeichern aufgeht, und – nur online – Störungsbetrieb auslösen. PowerPoint/Excel haben keinen
    /// Rückfall: Große Dateien laden online legitim länger als 60 s, ein stiller Rückfall öffnete sie doppelt. Ihr
    /// Fenster bleibt, bis das Dokument offen ist, geklickt wird oder 5 Min. vergangen sind.
    /// Die Fristen gelten nach der Uhr: Antwortet Office nur zäh, werden die Runden kürzer, nicht die Kontrolle
    /// länger. Ausnahme Ruhezustand: Die verschlafene Zeit verlängert die Frist. `token` nur bei Word: Die
    /// Word-Sperre wird auf jedem Rückweg freigegeben (`defer`), damit weitere Dokumente nicht bis zum Ablauf der
    /// Sperre warten.
    private static func verifyOpened(_ file: URL, app: OfficeApp, webURL: String, token: UUID?) async {
        let start = Date()
        let fallback = app == .word
        let limit = fallback ? verifyGiveUpAfter : verifyPanelMaxAfter
        // Im Ruhezustand verstrichene Zeit – zählt weder für die Frist noch für Fenster und erneute Übergabe.
        var slept: TimeInterval = 0
        func elapsed() -> TimeInterval { Date().timeIntervalSince(start) - slept }
        func remaining() -> TimeInterval { limit - elapsed() }
        func extendWordLock() {
            if let token = token, wordBusyToken == token { wordBusyUntil = Date().addingTimeInterval(remaining() + wordBusyMargin) }
        }
        // Dauerte ein Schritt mehr als 10 s länger als vorgesehen, schlief der Mac: Lücke nicht mitzählen.
        func noteSleep(since began: Date, expected: TimeInterval) {
            let gap = Date().timeIntervalSince(began) - expected
            guard gap > verifySleepGap else { return }
            slept += gap
            Log.info("Ruhezustand während der Kontrolle von „\(file.lastPathComponent)“ – Frist um \(Int(gap)) s verlängert")
            extendWordLock()
        }
        extendWordLock()
        // Eigenes Fenster je Kontrolle: Ein zweites Dokument übernimmt nicht das Fenster des ersten.
        let panel = WaitingPanel()
        defer {
            panel.hide()
            if let token = token, wordBusyToken == token { wordBusyUntil = nil }
        }
        // Word zeigt den Online-Namen, evtl. ohne Endung.
        let online = webURL.split(separator: "/").last.map { String($0).removingPercentEncoding ?? String($0) }
        let names = [file.lastPathComponent, online ?? ""].filter { !$0.isEmpty }.flatMap { n -> [String] in
            let nfc = n.precomposedStringWithCanonicalMapping
            return [nfc, (nfc as NSString).deletingPathExtension]
        }
        // Ist das Dokument offen? nil = keine Berechtigung, dann lässt sich nichts prüfen. Zeitüberschreitung oder
        // anderer Skriptfehler zählt als „noch nicht offen“: Office beantwortet Apple Events oft nicht, solange es
        // ein Cloud-Dokument lädt – genau dann müssen Fenster, Klick und Frist erhalten bleiben.
        func isOpen(timeout: TimeInterval) async -> Bool? {
            let began = Date()
            let result = await AppleScriptRunner.run(documentNamesScript(app), timeout: timeout)
            noteSleep(since: began, expected: timeout)
            if result.permissionDenied { return nil }
            guard let output = result.output else { return false }
            let open = output.split(separator: "\n").map { String($0).precomposedStringWithCanonicalMapping }
            // Office meldet Sonderzeichen evtl. als „^M“ (+), „^0“ (&), „^N“ (#) – sonst wird ein längst offenes
            // Dokument nicht erkannt und „öffnet ungewöhnlich lange“ erscheint trotzdem (2026-11-29).
            return open.contains(where: { doc in names.contains { PathResolver.officeNameMatches(doc, $0) } })
        }
        // Klick im Fenster auswerten; true = Kontrolle beendet.
        func handleChoice() -> Bool {
            switch panel.choice {
            case .local?:
                panel.hide()
                Log.info("Lokal öffnen gewählt – „\(file.lastPathComponent)“ wird lokal geöffnet (\(app.displayName) öffnet ungewöhnlich lange)")
                openLocally(file, app)
                Outage.shared.trigger(reason: "Lokal öffnen gewählt")
                return true
            case .cancel?:
                panel.hide()
                Log.info("Öffnen abgebrochen: „\(file.lastPathComponent)“ (\(app.displayName) öffnet ungewöhnlich lange)")
                return true
            case nil:
                return false
            }
        }
        var panelShown = false
        var handedOverAgain = false
        while remaining() > 0 {
            // 2 s je Runde, in kurzen Schritten, damit ein Klick im Fenster sofort wirkt.
            let roundEnd = Date().addingTimeInterval(min(2, max(0, remaining())))
            while panel.choice == nil, roundEnd.timeIntervalSinceNow > 0 {
                let step = min(0.25, max(0, roundEnd.timeIntervalSinceNow))
                let began = Date()
                try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
                noteSleep(since: began, expected: step)
            }
            if handleChoice() { return }
            if !panelShown, elapsed() >= verifyPanelAfter {
                panelShown = true
                panel.show("„\(file.lastPathComponent)“ öffnet ungewöhnlich lange …", buttons: [.local, .cancel])
            }
            if app == .word, !handedOverAgain, elapsed() >= verifyRetryAfter {
                handedOverAgain = true
                Log.info("„\(file.lastPathComponent)“ ist nach \(Int(verifyRetryAfter)) s nicht offen – Adresse wird erneut an Word übergeben")
                let began = Date()
                _ = await handOver(webURL, app: .word)
                // `open` hat ein Zeitlimit von 10 s.
                noteSleep(since: began, expected: 10)
            }
            // Kurzes Zeitlimit (etwas über dem `with timeout` im Skript), höchstens bis zur Frist.
            let left = remaining()
            guard left > 0.5 else { break }
            // Ohne Berechtigung lässt sich nichts prüfen: Fenster schließen (`defer`), kein Störungsbetrieb.
            guard let open = await isOpen(timeout: min(6, left)) else { return }
            // Ist das Dokument inzwischen offen, gilt das vor einem Klick während der Abfrage – sonst ginge es doppelt auf.
            if open { return }
            if handleChoice() { return }
        }
        // Ein Klick genau zur Frist zählt noch.
        if handleChoice() { return }
        let waited = Int(elapsed())
        guard fallback else {
            Log.info("„\(file.lastPathComponent)“ ist nach \(waited) s in \(app.displayName) noch nicht offen – Kontrolle beendet, "
                + "kein lokales Öffnen (große Dateien laden online lange)")
            return
        }
        // Letzte Abfrage vor dem Rückfall (z. B. nach dem Aufwachen fertig geladen) – sonst ginge es doppelt auf.
        guard let openAtLast = await isOpen(timeout: 6), !openAtLast else { return }
        if handleChoice() { return }
        panel.hide()
        Log.error("\(app.displayName) hat „\(file.lastPathComponent)“ nach \(waited) s nicht geöffnet. Lokaler Pfad: \(file.path) – erzeugte Adresse: \(webURL)")
        openLocally(file, app)
        // Offline ist keine Störung bei Microsoft – sonst bliebe der Störungsbetrieb nach der Wiederverbindung 30 Min.
        if Connectivity.shared.isOnline {
            Outage.shared.trigger(reason: "\(app.displayName) öffnet nicht")
        } else {
            Log.info("Offline – kein Störungsbetrieb")
        }
    }

    /// Office-Adresse wie bei „In Desktop-App öffnen“ in OneDrive im Web. Word für Mac ignoriert die
    /// dokumentierte Kurzform `ms-word:ofe|u|<URL>`; es öffnet das Dokument nur mit `or` (Herkunft),
    /// `ct` (Zeitstempel in ms) und `cid` (Korrelations-ID) und mit `%7C` statt `|` als Trennzeichen –
    /// beides auf einem Mac getestet. Die Werte werden bei jedem Aufruf neu erzeugt.
    static func officeURI(_ app: OfficeApp, _ webURL: String) -> String {
        let fields = [
            "ofe",
            "or", UUID().uuidString.lowercased() + "_0",
            "ct", String(Int64(Date().timeIntervalSince1970 * 1000)),
            "cid", UUID().uuidString.lowercased(),
            "u", webURL,
        ]
        return "\(app.scheme):" + fields.joined(separator: "%7C")
    }

    private enum OpenOutcome { case opened, timedOut, failed(Int32), notStarted(String) }

    /// `open` kehrt erst zurück, wenn Office die Adresse angenommen hat. Hängt Office, darf das nicht die
    /// Menüleiste (und die Fristen in `verifyOpened`) blockieren: außerhalb des Hauptthreads und mit Zeitlimit.
    private static func openWithLaunchServices(_ uri: String) async -> Bool {
        let outcome: OpenOutcome = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runOpen(uri, timeout: 10))
            }
        }
        switch outcome {
        case .opened: return true
        case .timedOut: Log.error("open hat nach 10 s nicht geantwortet – Office reagiert nicht")
        case .failed(let status): Log.error("open beendet mit Status \(status)")
        case .notStarted(let message): Log.error("open fehlgeschlagen: \(message)")
        }
        return false
    }

    private nonisolated static func runOpen(_ uri: String, timeout: TimeInterval) -> OpenOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [uri]
        do {
            try process.run()
        } catch {
            return .notStarted(error.localizedDescription)
        }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()
        // Vom Wächter beendet: `open` endet dann durch das Signal statt mit einem Status.
        if process.terminationReason == .uncaughtSignal { return .timedOut }
        return process.terminationStatus == 0 ? .opened : .failed(process.terminationStatus)
    }

    /// Schickt die Adresse unverändert (ohne URL-Kodierung von „|“) als GetURL-Event an die Office-App.
    private static func sendGetURL(_ uri: String, to app: OfficeApp) -> Bool {
        let target = NSAppleEventDescriptor(bundleIdentifier: app.bundleID)
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass),
                                           eventID: AEEventID(kAEGetURL),
                                           targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: uri), forKeyword: AEKeyword(keyDirectObject))
        do {
            _ = try event.sendEvent(options: [.noReply], timeout: 10)
            return true
        } catch {
            Log.error("Apple Event an \(app.displayName) fehlgeschlagen: \(error.localizedDescription) – "
                + "ggf. unter Systemeinstellungen → Datenschutz & Sicherheit → Automation erlauben")
            return false
        }
    }

    private static func openWebURL(_ webURL: String, with app: OfficeApp) async -> Bool {
        guard let url = URL(string: webURL), let appURL = app.applicationURL else { return false }
        do {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
            return true
        } catch {
            Log.error("Web-Adresse an \(app.displayName) fehlgeschlagen: \(error.localizedDescription)")
            return false
        }
    }

    private static func runningInstance(_ app: OfficeApp) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).first { !$0.isTerminated }
    }

    /// Startet die Office-App, falls nötig, und wartet, bis sie Dokumente annehmen kann.
    /// Liefert false, wenn im Wartefenster „Abbrechen“ gewählt wurde – dann nichts öffnen.
    private static func ensureRunning(_ app: OfficeApp) async -> Bool {
        if let running = runningInstance(app), running.isFinishedLaunching { return true }
        // Eigenes Fenster je Aufruf, wie in `verifyOpened`: Ein „Abbrechen“ gilt nur für dieses Öffnen.
        let waitingPanel = WaitingPanel()
        waitingPanel.show("\(app.displayName) wird gestartet …", buttons: [.cancel])
        defer { waitingPanel.hide() }
        // Ohne App weiter wie bisher: Die Übergabe scheitert dann und `launchCloud` öffnet lokal.
        if runningInstance(app) == nil {
            guard let appURL = app.applicationURL else { return true }
            Log.info("\(app.displayName) läuft noch nicht – wird zuerst gestartet")
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
        }
        let start = Date()
        while Date().timeIntervalSince(start) < 30 {
            if waitingPanel.choice == .cancel { return false }
            if let running = runningInstance(app), running.isFinishedLaunching { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        // Office meldet „fertig“, bevor Anmeldung und Startfenster bereit sind. In kurzen Schritten warten,
        // damit „Abbrechen“ sofort wirkt.
        let settle = Date()
        while Date().timeIntervalSince(settle) < 2 {
            if waitingPanel.choice == .cancel { return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if waitingPanel.choice == .cancel { return false }
        Log.info("\(app.displayName) bereit nach \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
        return true
    }

    static func openLocally(_ file: URL, _ app: OfficeApp) {
        guard let appURL = app.applicationURL else {
            showError("Microsoft \(app.displayName) wurde auf diesem Mac nicht gefunden.")
            return
        }
        Log.info("Öffne lokal mit \(app.displayName): \(file.path)")
        AppState.recordOpen(file, online: false)
        OfficeIntegration.shared.keepLocal(file)
        OneDriveHealth.shared.watch(file)
        NSWorkspace.shared.open([file], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { Log.error("Lokales Öffnen fehlgeschlagen: \(error.localizedDescription)") }
        }
    }

    private enum Choice { case local, wait, online, cancel }

    private static func askWhatToDo(_ file: URL, conflict: Bool) -> Choice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if conflict {
            alert.messageText = "„\(file.lastPathComponent)“ hat einen Synchronisierungskonflikt"
            alert.informativeText = "OneDrive konnte zwei Versionen dieser Datei nicht zusammenführen. Klicke auf das OneDrive-Symbol in der Menüleiste, um den Konflikt zu lösen, oder öffne die Datei vorerst ohne AutoSpeichern."
        } else {
            alert.messageText = "„\(file.lastPathComponent)“ wird noch hochgeladen"
            alert.informativeText = "OneDrive hat die letzten Änderungen noch nicht hochgeladen. Wenn du die Datei jetzt mit AutoSpeichern öffnest, fehlen diese Änderungen möglicherweise."
        }
        var choices: [Choice] = [.local]
        alert.addButton(withTitle: "Ohne AutoSpeichern öffnen")
        if !conflict {
            alert.addButton(withTitle: "Weiter warten")
            choices.append(.wait)
        }
        alert.addButton(withTitle: "Trotzdem mit AutoSpeichern öffnen")
        choices.append(.online)
        alert.addButton(withTitle: "Abbrechen")
        choices.append(.cancel)
        NSApp.activate(ignoringOtherApps: true)
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices.indices.contains(index) ? choices[index] : .cancel
    }

    static func showError(_ text: String) {
        Log.error(text)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "OneDrive Opener"
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

/// Knöpfe im Wartefenster: `.local` öffnet ohne AutoSpeichern, `.cancel` bricht das Öffnen ab.
enum PanelButton { case local, cancel }

/// Kleines Fenster mit Drehrad und Text, optional mit Knöpfen darunter. Die Wahl steht danach in `choice`;
/// die Warteschleifen fragen sie ab (Polling) – das Fenster schließt sich beim Klick selbst.
@MainActor
final class WaitingPanel: NSObject {
    /// Gewählter Knopf seit dem letzten `show`; nil, solange nichts geklickt wurde.
    private(set) var choice: PanelButton?

    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private let localButton = NSButton(title: "Lokal öffnen", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Abbrechen", target: nil, action: nil)
    private let buttonRow = NSStackView()

    /// Ohne `buttons` wie bisher nur Drehrad und Text; mit Knöpfen wächst das Fenster nach unten.
    func show(_ text: String, buttons: [PanelButton] = [], localTitle: String = "Lokal öffnen") {
        choice = nil
        label.stringValue = text
        let panel = self.panel ?? makePanel()
        localButton.title = localTitle
        localButton.isHidden = !buttons.contains(.local)
        cancelButton.isHidden = !buttons.contains(.cancel)
        buttonRow.isHidden = buttons.isEmpty
        var height: CGFloat = 70
        if !buttons.isEmpty, let content = panel.contentView {
            height = max(70, content.fittingSize.height)
        }
        panel.setContentSize(NSSize(width: 420, height: height))
        panel.center()
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    @objc private func clicked(_ sender: NSButton) {
        choice = sender === localButton ? .local : .cancel
        hide()
    }

    private func makePanel() -> NSPanel {
        // Nicht aktivierend: Die App ist meist nicht aktiv, die Knöpfe müssen trotzdem beim ersten Klick wirken.
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 70),
                        styleMask: [.titled, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        p.title = "OneDrive Opener"
        p.level = .floating
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        label.lineBreakMode = .byTruncatingMiddle
        let row = NSStackView(views: [spinner, label])
        row.spacing = 10
        for button in [cancelButton, localButton] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = #selector(clicked(_:))
        }
        // Hauptaktion rechts, wie in macOS-Dialogen.
        buttonRow.setViews([cancelButton, localButton], in: .trailing)
        let stack = NSStackView(views: [row, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.distribution = .fill
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        p.contentView = stack
        panel = p
        return p
    }
}
