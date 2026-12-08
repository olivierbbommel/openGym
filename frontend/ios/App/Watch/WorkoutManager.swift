import CoreLocation
import Foundation
import HealthKit

/*
 * Apple Health on the watch, behind the phone's Apple Health switch (Settings → Data on the iPhone,
 * sent with every snapshot as settings.health): a strength-training workout session as soon
 * as a workout starts here or is picked up from the phone, showing the live heart rate and keeping
 * the watch app running with the wrist down (so the rest still taps the wrist on time), and the
 * workout saved to Apple Health when it ends. Off, nothing of this runs and nothing is asked.
 *
 * The heart rate arrives two ways at once, whichever is first: the workout builder's statistics
 * and an anchored query on heart-rate samples, which carry their own time (the sets' and rests'
 * heart rates are worked out from those times). Until the first reading: "measuring".
 * The permission is asked when the phone's switch turns it on, at the start screen, never in the
 * middle of the first set. A workout started on the iPhone can open the app (HealthKit's
 * startWatchApp, WatchAppDelegate): the session starts then, and gets the workout's id when it comes.
 */
final class WorkoutManager: NSObject, ObservableObject, HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate, CLLocationManagerDelegate {
    static let enabledKey = "healthEnabled"

    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: WorkoutManager.enabledKey) {
        didSet { UserDefaults.standard.set(enabled, forKey: WorkoutManager.enabledKey) }
    }
    @Published private(set) var heartRate: Double?
    /// A workout session is running: watchOS keeps the app in front, and the phone, told
    /// (SessionStore.sendStatus), leaves the end of a rest to the watch.
    @Published private(set) var running = false { didSet { if running != oldValue { DispatchQueue.main.async { self.onStatus?() } } } }
    /// Why the last session did not start or stopped (the debug screen, a long press on the start screen).
    @Published private(set) var lastError: String?
    /// A session runs and no reading has come yet.
    var measuring: Bool { running && heartRate == nil }

    private let store = HKHealthStore()
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var query: HKAnchoredObjectQuery?
    /// Every reading of the session, by its own time, for each set's and rest's heart rate.
    private var samples: [(Date, Double)] = []
    private let bpm = HKUnit.count().unitDivided(by: .minute())
    /// A workout to measure (started here or picked up), even before the permission answer.
    private var wanted = false
    /// recoverActiveWorkoutSession is under way: no new session meanwhile (it would end that one).
    private var recovering = false
    /// A start asked for during that recovery: done once watchOS said it kept no session.
    private var pendingStart: SessionPolicy.Trigger?

    /// { avg, max } over a stretch of the session, or nil without readings in it.
    func stats(from start: Date, to end: Date) -> [String: Double]? {
        let inside = samples.filter { $0.0 >= start && $0.0 <= end }.map { $0.1 }
        guard !inside.isEmpty else { return nil }
        let avg = inside.reduce(0, +) / Double(inside.count)
        return ["avg": avg.rounded(), "max": (inside.max() ?? avg).rounded()]
    }

    /// Asks for what the session needs: saving workouts, reading the heart rate.
    func requestAuthorization(_ done: @escaping (Bool) -> Void) {
        guard HKHealthStore.isHealthDataAvailable() else { done(false); return }
        var share: Set<HKSampleType> = [HKObjectType.workoutType()]
        var read: Set<HKObjectType> = [HKObjectType.workoutType()]
        if let hr = HKObjectType.quantityType(forIdentifier: .heartRate) { read.insert(hr) }
        // The calories the workout burned, for the summary at its end (and in Apple Health).
        if let kcal = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) { share.insert(kcal); read.insert(kcal) }
        // Where the workout was (Fitness shows it on a map), and the effort it took (watchOS 11).
        share.insert(HKSeriesType.workoutRoute())
        if #available(watchOS 11.0, *), let effort = HKObjectType.quantityType(forIdentifier: .workoutEffortScore) { share.insert(effort) }
        store.requestAuthorization(toShare: share, read: read) { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }

    /// Apple Health on since before the route and the effort were asked for (build 21): asked once,
    /// at the start screen (WatchAppDelegate), not when a workout begins.
    func askForNewTypes() {
        guard enabled, HKHealthStore.isHealthDataAvailable() else { return }
        if store.authorizationStatus(for: HKSeriesType.workoutRoute()) == .notDetermined {
            requestAuthorization { _ in }
        } else if locations.authorizationStatus == .notDetermined {
            // The location, also here rather than when a workout starts (build 21 asked then).
            locations.requestWhenInUseAuthorization()
        }
    }

    /// "on", "off" or "denied", for the phone's Settings → Apple Watch.
    var status: String {
        guard HKHealthStore.isHealthDataAvailable() else { return "off" }
        if store.authorizationStatus(for: HKObjectType.workoutType()) == .sharingDenied { return "denied" }
        return enabled ? "on" : "off"
    }

    /// The phone's setting, when it sends one: on asks for the permission (once) right away.
    func syncSetting(_ on: Bool?) {
        guard let on = on, on != enabled else { return }
        if on {
            requestAuthorization { ok in
                self.enabled = ok
                if ok && self.wanted { self.start() }
                self.onStatus?()
            }
        } else {
            enabled = false
            end(save: true)
            onStatus?()
        }
    }

    /// Told when the status changes (SessionStore reports it to the phone).
    var onStatus: (() -> Void)?

    /// The workout's id, for Apple Health's sync identifier (the phone writes none of its own then).
    private var workoutId: String?
    /// The id the running session carries already.
    private var tagged: String?

    /// One workout in Apple Health, not two: the phone skips writing one with this sync id.
    private func tag() {
        guard let b = builder, let wid = workoutId, tagged != wid else { return }
        tagged = wid
        // A second session for the same workout (the first one ended by watchOS and saved, see
        // salvage) is a second part in Apple Health: "-2", "-3", never the first part's id again.
        var parts = UserDefaults.standard.dictionary(forKey: WorkoutManager.partsKey) as? [String: Int] ?? [:]
        if freshSession { parts = [wid: (parts[wid] ?? 0) + 1]; UserDefaults.standard.set(parts, forKey: WorkoutManager.partsKey) }
        freshSession = false
        let part = max(1, parts[wid] ?? 1)
        b.addMetadata([HKMetadataKeySyncIdentifier: "opengym-w-\(wid)" + (part > 1 ? "-\(part)" : ""), HKMetadataKeySyncVersion: 1,
                       HKMetadataKeyIndoorWorkout: true, HKMetadataKeyWorkoutBrandName: "OliGym"]) { _, _ in }
    }
    private static let partsKey = "healthParts"
    /// The session was started by this launch (not handed back by watchOS): a new part when tagged.
    private var freshSession = false

    /* ---------- a log of the session, for the debug screen (a long press on the start screen) ---------- */

    @Published private(set) var log: [String] = UserDefaults.standard.stringArray(forKey: "healthLog") ?? []
    func note(_ line: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium)
        DispatchQueue.main.async {
            self.log = Array((self.log + ["\(stamp) \(line)"]).suffix(40))
            UserDefaults.standard.set(self.log, forKey: "healthLog")
        }
    }

    /* ---------- one workout session at a time (WatchCore SessionPolicy) ---------- */

    private static let yieldedKey = "sessionYieldedFor"
    /// The workout during which another app took the workout session (Apple's Workout app, a gym
    /// machine): OliGym does not take it back for that workout. Kept across a relaunch.
    @Published private(set) var yieldedFor: String? = UserDefaults.standard.string(forKey: WorkoutManager.yieldedKey) {
        didSet { UserDefaults.standard.set(yieldedFor, forKey: WorkoutManager.yieldedKey) }
    }
    /// The running workout records in another app (the watch says so, and offers Record here).
    var yielded: Bool { yieldedFor != nil && yieldedFor == workoutId }

    private static let elsewhereKey = "recordElsewhere"
    /// Let another app record (the ⋯ menu): Apple's Workout app records the workout (a gym machine
    /// through it, say) and OliGym only logs the sets, reading the heart rate from Health. It never
    /// starts a session then, unless asked to (Record here): watchOS gives no way to see another
    /// app's session before ours would end it.
    @Published var recordElsewhere: Bool = UserDefaults.standard.bool(forKey: WorkoutManager.elsewhereKey) {
        didSet { UserDefaults.standard.set(recordElsewhere, forKey: WorkoutManager.elsewhereKey) }
    }
    /// No session of ours while a workout runs: another app records, or this one was asked not to.
    var recordsElsewhere: Bool { wanted && !running && (yielded || recordElsewhere) }

    private var live: Bool {
        guard let s = session else { return false }
        return [HKWorkoutSessionState.running, .prepared, .paused, .notStarted].contains(s.state)
    }

    /// A session lost: another app took it (the workout yields to it), or it failed on its own
    /// (dropped, and started again when the app is next in front, as in build 14).
    private func lost(_ how: SessionPolicy.Loss, _ message: String) {
        lastError = message
        note("session lost: \(message)")
        let wid = workoutId
        if let s = session, let b = builder { salvage(s, b) }
        drop()
        if SessionPolicy.yields(after: how, workoutRunning: wanted && wid != nil) {
            yieldedFor = wid
            // The other app's heart rate still reaches Health: read from there.
            if enabled { startQuery(from: Date()) }
        }
    }

    /// A workout started here or picked up from the phone: the session starts now, unless another
    /// app records this workout already (SessionPolicy: only a new workout or Record here take
    /// the session from it, never the app coming back to the front).
    func start(workoutId wid: String? = nil, trigger: SessionPolicy.Trigger = .newWorkout) {
        wanted = true
        if let wid = wid { workoutId = wid }
        if SessionPolicy.clearsYield(trigger) { yieldedFor = nil }
        // Already running (opened by the phone before its workout arrived): only the id to add.
        if live { tag(); return }
        // watchOS is handing back the session of this app's last launch (recover): that one, not a
        // second one, which would end it and lose all it measured.
        if recovering { pendingStart = trigger; note("session start waits for watchOS's recovery"); return }
        // A session that failed or was ended by the system is no session: saved and dropped first.
        if let s = session, let b = builder { salvage(s, b) }
        if session != nil { drop() }
        guard SessionPolicy.shouldStart(trigger, yielded: yielded, live: false, elsewhere: recordElsewhere) else {
            // Another app records: its heart rate still reaches Health, read from there.
            if enabled, query == nil { startQuery(from: Date()) }
            return
        }
        guard enabled, HKHealthStore.isHealthDataAvailable() else { return }
        let config = HKWorkoutConfiguration()
        config.activityType = .traditionalStrengthTraining
        config.locationType = .indoor
        do {
            let s = try HKWorkoutSession(healthStore: store, configuration: config)
            let b = s.associatedWorkoutBuilder()
            b.dataSource = HKLiveWorkoutDataSource(healthStore: store, workoutConfiguration: config)
            s.delegate = self
            b.delegate = self
            session = s
            builder = b
            freshSession = true
            route = HKWorkoutRouteBuilder(healthStore: store, device: nil)
            samples = []
            heartRate = nil
            calories = nil
            let now = Date()
            s.startActivity(with: now)
            b.beginCollection(withStart: now) { _, _ in }
            tagged = nil
            tag()
            startQuery(from: now)
            running = true
            note("session started")
            locate()
        } catch {
            session = nil
            builder = nil
            lastError = error.localizedDescription
            note("session refused: \(error.localizedDescription)")
            // Another app records a workout right now: that one is left alone.
            if (error as? HKError)?.code == .errorAnotherWorkoutSessionStarted, let wid = workoutId { yieldedFor = wid }
        }
    }

    /// The app was killed (or crashed) with a workout session running: watchOS kept the session and
    /// hands it back here, with everything it measured. Taken up as if never gone; a session this
    /// launch started meanwhile is dropped (one workout in Apple Health, not two).
    /// `done`: told once a session came back and is held here (SessionStore ends it when the workout
    /// had already ended on the phone by then).
    func recover(workoutId wid: String?, startIfNone: Bool = false, done: (() -> Void)? = nil) {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        recovering = true
        store.recoverActiveWorkoutSession { recovered, _ in
            DispatchQueue.main.async {
                self.recovering = false
                let pending = self.pendingStart ?? (startIfNone ? .activation : nil)
                self.pendingStart = nil
                let startNow = { if let t = pending, self.wanted || wid != nil { self.start(workoutId: wid ?? self.workoutId, trigger: t) } }
                guard let s = recovered else {
                    // Nothing kept running: a workout here still gets its session.
                    startNow()
                    return
                }
                let b = s.associatedWorkoutBuilder()
                if s.state == .ended || s.state == .stopped {
                    // Ended while the app was gone: what it measured is saved, not lost.
                    self.note("recovered an ended session")
                    self.salvage(s, b)
                    startNow()
                    return
                }
                // Asked twice (the relaunch and WatchAppDelegate): the session is held here already.
                if let held = self.session, held.startDate == s.startDate, self.live { done?(); return }
                if let other = self.session, other !== s {
                    other.end()
                    self.builder?.discardWorkout()
                }
                self.note("session recovered after a relaunch")
                b.dataSource = HKLiveWorkoutDataSource(healthStore: self.store, workoutConfiguration: s.workoutConfiguration)
                s.delegate = self
                b.delegate = self
                self.session = s
                self.builder = b
                self.freshSession = false
                // The last launch's location fixes went with it: taken again for this one.
                self.route = HKWorkoutRouteBuilder(healthStore: self.store, device: nil)
                self.wanted = true
                if let wid = wid { self.workoutId = wid }
                self.tagged = nil
                self.tag()
                if let q = self.query { self.store.stop(q) }
                self.startQuery(from: s.startDate ?? Date())
                self.running = true
                self.locate()
                done?()
            }
        }
    }

    /// No workout on this watch any more, yet a workout session of ours runs: one watchOS handed back
    /// after a relaunch once the phone's end had already come (end() found nothing to end then), or
    /// one nothing ever ended. watchOS keeps bringing a workout app back to the front while its
    /// session runs, so it ends here, saved (its sync id keeps it one workout with the phone's).
    /// One held here ends at once; else watchOS is asked for one it kept running for this app.
    func endOrphan() {
        wanted = false
        if session != nil || running { end(save: true); return }
        guard HKHealthStore.isHealthDataAvailable() else { return }
        store.recoverActiveWorkoutSession { recovered, _ in
            DispatchQueue.main.async {
                // One already ended (just finished here) is no orphan: finishing it again fails.
                guard let s = recovered, self.session == nil, !self.wanted, s.state != .ended, s.state != .stopped else { return }
                let b = s.associatedWorkoutBuilder()
                s.delegate = self
                b.delegate = self
                self.session = s
                self.builder = b
                self.lastError = "a workout session left running with no workout: ended"
                self.note(self.lastError ?? "")
                self.end(save: true)
            }
        }
    }

    /// Takes out of Apple Health the workouts this app saved under these sync ids (workouts deleted
    /// in openGym), with the calories saved along with them. Heart-rate readings are the watch's
    /// sensors' own and stay, as with Apple's Workout app. `done` gets the ids that are settled:
    /// removed, or with no copy of this app's to remove. Nothing settled when Health could not be
    /// read or the delete was refused: the next snapshot tries again.
    /// `keepTrying`: ids of workouts that ran here just now, whose copy may still be on its way
    /// into Health (a workout deleted on the phone while the watch was still saving it): not
    /// settled while no copy is found, so the next snapshot looks again.
    func deleteWorkouts(syncIds ids: [String], keepTrying: Set<String> = [], done: @escaping ([String]) -> Void) {
        guard HKHealthStore.isHealthDataAvailable(), !ids.isEmpty else { done([]); return }
        // A workout's later parts too (tag: "-2", "-3"...), each held under its workout's own id.
        let predicate = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier,
                                                    allowedValues: ids.flatMap { id in [id] + (2...6).map { "\(id)-\($0)" } })
        let base: (String) -> String = { sid in ids.first { sid == $0 || sid.hasPrefix($0 + "-") } ?? sid }
        let q = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { [weak self] _, found, error in
            guard let self = self else { return }
            if error != nil { DispatchQueue.main.async { done([]) }; return }
            let me = Bundle.main.bundleIdentifier ?? ""
            let mine = (found as? [HKWorkout] ?? []).filter { $0.sourceRevision.source.bundleIdentifier == me }
            let held = Set(mine.compactMap { ($0.metadata?[HKMetadataKeySyncIdentifier] as? String).map(base) })
            // Settled without a delete: no copy of this app's, and not one that may still come.
            let nothing = ids.filter { !held.contains($0) && !keepTrying.contains($0) }
            if mine.isEmpty { DispatchQueue.main.async { done(nothing) }; return }
            let group = DispatchGroup()
            if let kcal = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) {
                for w in mine {
                    group.enter()
                    self.store.deleteObjects(of: kcal, predicate: HKQuery.predicateForObjects(from: w)) { _, _, _ in group.leave() }
                }
            }
            group.notify(queue: .global()) {
                self.store.delete(mine) { ok, _ in
                    DispatchQueue.main.async { done(ok ? nothing + Array(held) : nothing) }
                }
            }
        }
        store.execute(q)
    }

    private func startQuery(from start: Date) {
        guard let type = HKQuantityType.quantityType(forIdentifier: .heartRate) else { return }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: nil, options: .strictStartDate)
        let handler: (HKAnchoredObjectQuery, [HKSample]?, [HKDeletedObject]?, HKQueryAnchor?, Error?) -> Void = { [weak self] _, added, _, _, _ in
            guard let self = self else { return }
            let readings = (added as? [HKQuantitySample] ?? []).map { ($0.endDate, $0.quantity.doubleValue(for: self.bpm)) }
            guard !readings.isEmpty else { return }
            DispatchQueue.main.async { self.add(readings) }
        }
        let q = HKAnchoredObjectQuery(type: type, predicate: predicate, anchor: nil, limit: HKObjectQueryNoLimit, resultsHandler: handler)
        q.updateHandler = handler
        query = q
        store.execute(q)
    }

    /// When the badge last changed: it follows the readings at most every few seconds (a redraw of
    /// the page each time costs battery), sooner when the number really moves.
    private var shownAt = Date.distantPast

    private func add(_ readings: [(Date, Double)]) {
        for r in readings where !samples.contains(where: { abs($0.0.timeIntervalSince(r.0)) < 0.5 }) { samples.append(r) }
        samples.sort { $0.0 < $1.0 }
        guard let last = samples.last?.1 else { return }
        let now = Date()
        if heartRate == nil || abs((heartRate ?? 0) - last) >= 5 || now.timeIntervalSince(shownAt) >= 4 {
            if heartRate != last { heartRate = last }
            shownAt = now
        }
    }

    /// The whole session's heart rate and calories, for the summary.
    struct Totals {
        var hrAvg: Double?
        var hrMax: Double?
        var calories: Double?
    }

    /// The workout ended: saved to Apple Health, or dropped when `save` is false. `totals` gets the
    /// session's heart rate and calories (nothing when no session ran).
    func end(save: Bool, effort: Double? = nil, totals: ((Totals) -> Void)? = nil) {
        wanted = false
        yieldedFor = nil
        workoutId = nil
        if let q = query { store.stop(q); query = nil }
        let all = samples.map { $0.1 }
        let hr = Totals(hrAvg: all.isEmpty ? nil : (all.reduce(0, +) / Double(all.count)).rounded(), hrMax: all.max()?.rounded(), calories: nil)
        stopLocating()
        guard let s = session, let b = builder else {
            if let totals = totals { DispatchQueue.main.async { totals(Totals()) } }
            return
        }
        note(save ? "workout finished" : "workout discarded")
        let r = route
        s.end()
        b.endCollection(withEnd: Date()) { _, _ in
            var out = hr
            if let kcalType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned),
               let kcal = b.statistics(for: kcalType)?.sumQuantity()?.doubleValue(for: .kilocalorie()), kcal > 0 {
                out.calories = kcal.rounded()
            }
            if let totals = totals { DispatchQueue.main.async { totals(out) } }
            if save {
                self.finish(b, route: r, effort: effort)
            } else {
                b.discardWorkout()
            }
        }
        session = nil
        builder = nil
        // At once, not later on the main queue: a start() right after this end() set running to
        // true, and a late false here left the new session running while the app said it was not
        // (rest-end notifications on top of the workout, the watch face after each rest).
        running = false
        heartRate = nil
    }

    /// Saves what a builder collected, its route with it, and the workout's effort (1 to 10, watchOS 11+).
    private func finish(_ b: HKLiveWorkoutBuilder, route: HKWorkoutRouteBuilder? = nil, effort: Double? = nil) {
        b.finishWorkout { [weak self] workout, error in
            guard let self = self else { return }
            guard let w = workout else { self.note("save failed: \(error?.localizedDescription ?? "no workout")"); return }
            self.note("saved to Apple Health: \(Int((w.duration / 60).rounded())) min")
            route?.finishRoute(with: w, metadata: nil) { saved, error in
                self.note(saved != nil ? "location saved with it" : "no location: \(error?.localizedDescription ?? "no fix")")
            }
            guard let effort = effort, effort >= 1 else { return }
            if #available(watchOS 11.0, *), let type = HKQuantityType.quantityType(forIdentifier: .workoutEffortScore) {
                let sample = HKQuantitySample(type: type, quantity: HKQuantity(unit: .appleEffortScore(), doubleValue: min(10, effort.rounded())),
                                              start: w.startDate, end: w.endDate)
                self.store.relateWorkoutEffortSample(sample, with: w, activity: nil) { ok, error in
                    if !ok { self.note("effort not saved: \(error?.localizedDescription ?? "")") }
                }
            }
        }
    }

    /// A session ended by someone else (watchOS, another app's workout) or that failed: its builder
    /// still holds everything measured until then, saved as a workout of its own instead of lost.
    private func salvage(_ s: HKWorkoutSession, _ b: HKLiveWorkoutBuilder) {
        stopLocating()
        let r = route
        if s.state != .ended { s.end() }
        b.endCollection(withEnd: Date()) { [weak self] _, _ in self?.finish(b, route: r) }
    }

    /* ---------- where the workout is: a few location fixes for its route (Fitness's map) ---------- */

    private let locations = CLLocationManager()
    private var route: HKWorkoutRouteBuilder?
    private var locatingUntil = Date.distantPast
    private var fixes = 0

    /// A gym is indoors: a few good fixes at the start are enough to put it on the map, then the
    /// GPS is off again (battery). Never asked or used with Apple Health off.
    private func locate() {
        guard enabled, route != nil else { return }
        locations.delegate = self
        locations.activityType = .fitness
        locations.desiredAccuracy = kCLLocationAccuracyBest
        fixes = 0
        bestFix = nil
        locatingUntil = Date().addingTimeInterval(180)
        // Nothing comes after the 3 minutes on their own (a still gym): stop then anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 181) { [weak self] in
            if let self = self, Date() > self.locatingUntil { self.stopLocating() }
        }
        if locations.authorizationStatus == .notDetermined { locations.requestWhenInUseAuthorization() }
        locations.startUpdatingLocation()
    }

    /// The most accurate fix so far: indoors none may reach 100 m, and the gym's rough place on the
    /// map beats no map at all.
    private var bestFix: CLLocation?

    private func stopLocating() {
        locations.stopUpdatingLocation()
        locatingUntil = .distantPast
        if fixes == 0, let best = bestFix, let r = route {
            r.insertRouteData([best]) { _, _ in }
            fixes = 1
        }
        bestFix = nil
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations found: [CLLocation]) {
        guard running, route != nil else { stopLocating(); return }
        for f in found where f.horizontalAccuracy >= 0 && f.horizontalAccuracy < (bestFix?.horizontalAccuracy ?? 5000) { bestFix = f }
        let good = found.filter { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 100 }
        if let r = route, !good.isEmpty {
            r.insertRouteData(good) { _, _ in }
            fixes += good.count
        }
        if Date() > locatingUntil || fixes >= 5 { stopLocating() }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code == .denied { stopLocating() }
    }

    /* ---------- delegates ---------- */

    func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState, from fromState: HKWorkoutSessionState, date: Date) {
        // Ended by the system, not by end(): this object is spent. Left in place, it made every
        // later start() take it for a running session, and no workout was measured (or kept the
        // app in front) until the app was relaunched. The next start() (resume()) begins a new one.
        // end() forgets the session before it ends, so one still ours here was ended by someone
        // else: watchOS, for the workout another app started. OliGym yields for this workout.
        guard toState == .ended || toState == .stopped else { return }
        DispatchQueue.main.async {
            guard self.session === workoutSession else { return }
            self.lost(.anotherApp, "another app's workout took the session")
        }
    }

    func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        let other = (error as? HKError)?.code == .errorAnotherWorkoutSessionStarted
        DispatchQueue.main.async {
            guard self.session === workoutSession else { self.running = false; return }
            self.lost(other ? .anotherApp : .failed, error.localizedDescription)
        }
    }

    /// A session that is no more: forgotten, its readings kept for the sets already measured.
    private func drop() {
        stopLocating()
        route = nil
        if let q = query { store.stop(q); query = nil }
        session = nil
        builder = nil
        tagged = nil
        running = false
    }

    /// The app is back in front with a workout that should be measured and no session running
    /// (it failed, or watchOS ended it while another workout app ran): a new one starts.
    func resume(workoutId wid: String?) {
        guard wanted || wid != nil, enabled, !live, !recovering else { return }
        start(workoutId: wid, trigger: .activation)
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}

    /// Active calories so far, for the workout screen when it shows them (at most every 10 s).
    @Published private(set) var calories: Double?
    private var caloriesAt = Date.distantPast

    func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        if let kcalType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned), collectedTypes.contains(kcalType),
           let kcal = workoutBuilder.statistics(for: kcalType)?.sumQuantity()?.doubleValue(for: .kilocalorie()) {
            DispatchQueue.main.async {
                let now = Date()
                guard now.timeIntervalSince(self.caloriesAt) >= 10 || self.calories == nil else { return }
                self.caloriesAt = now
                let rounded = kcal.rounded()
                if self.calories != rounded { self.calories = rounded }
            }
        }
        guard let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate),
              collectedTypes.contains(hrType),
              let stats = workoutBuilder.statistics(for: hrType),
              let value = stats.mostRecentQuantity()?.doubleValue(for: bpm) else { return }
        let at = stats.mostRecentQuantityDateInterval()?.end ?? Date()
        DispatchQueue.main.async { self.add([(at, value)]) }
    }
}
