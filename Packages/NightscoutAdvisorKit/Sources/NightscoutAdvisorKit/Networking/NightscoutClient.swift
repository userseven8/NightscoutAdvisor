#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct NightscoutClient: Sendable {

    public enum ClientError: LocalizedError {
        case invalidURL
        case unauthorized
        case httpError(Int)
        case malformedPayload(String)

        public var errorDescription: String? {
            switch self {
            case .invalidURL:
                return "Please enter a valid Nightscout URL (for example, https://your-nightscout-host.example.com)."
            case .unauthorized:
                return "Nightscout returned 401/403 Unauthorized. Add a Read-Only API Token or API Secret in Settings."
            case .httpError(let code):
                return "Nightscout server returned HTTP \(code)."
            case .malformedPayload(let detail):
                return "Unable to parse Nightscout JSON (\(detail))."
            }
        }
    }

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchTelemetry(
        credentials: NightscoutCredentials,
        rollingDays: Int
    ) async throws -> NightscoutTelemetryBundle {
        guard let baseURL = credentials.normalizedBaseURL else {
            throw ClientError.invalidURL
        }

        let now = Date()
        let cutoffDate = now.addingTimeInterval(-Double(max(7, rollingDays)) * 86400.0)
        let treatmentsCutoffDate = cutoffDate.addingTimeInterval(-6.0 * 3600.0) // 6h DIA pre-warmup so boundary IOB is exact
        let cutoffMillis = Int64(cutoffDate.timeIntervalSince1970 * 1000.0)

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        isoFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        let cutoffISO = isoFormatter.string(from: treatmentsCutoffDate)

        let clampedDays = max(7, rollingDays)
        let profileLimit = max(200, clampedDays * 5)
        let cgmLimit = max(15000, clampedDays * 320)
        let treatmentsLimit = max(10000, clampedDays * 220)

        async let profilesData = performGET(
            baseURL: baseURL,
            path: "/api/v1/profile.json",
            queryItems: [URLQueryItem(name: "count", value: "\(profileLimit)")],
            credentials: credentials
        )
        async let cgmData = performGET(
            baseURL: baseURL,
            path: "/api/v1/entries/sgv.json",
            queryItems: [
                URLQueryItem(name: "find[date][$gte]", value: "\(cutoffMillis)"),
                URLQueryItem(name: "count", value: "\(cgmLimit)")
            ],
            credentials: credentials
        )
        async let treatmentsData = performGET(
            baseURL: baseURL,
            path: "/api/v1/treatments.json",
            queryItems: [
                URLQueryItem(name: "find[created_at][$gte]", value: cutoffISO),
                URLQueryItem(name: "count", value: "\(treatmentsLimit)")
            ],
            credentials: credentials
        )
        async let deviceStatusData = try? performGET(
            baseURL: baseURL,
            path: "/api/v1/devicestatus.json",
            queryItems: [URLQueryItem(name: "count", value: "15")],
            credentials: credentials
        )

        let (pBytes, cBytes, tBytes, dsBytes) = try await (profilesData, cgmData, treatmentsData, deviceStatusData)

        let (sortedProfiles, activeProfile) = try Self.parseProfilesWithActive(from: pBytes)
        let activeUnits = activeProfile?.units ?? .mgdL
        let cgmSamples = try Self.parseCGM(from: cBytes)
        let (boluses, carbs, tempBasals, overrides, exercises) = try Self.parseTreatmentsFull(from: tBytes, fallbackUnit: activeUnits)
        let detectedMode = dsBytes.flatMap { Self.detectDosingMode(from: $0) }

        return NightscoutTelemetryBundle(
            fetchedAt: now,
            sourceURL: baseURL.absoluteString,
            profiles: sortedProfiles,
            activeProfile: activeProfile,
            cgmSamples: cgmSamples,
            boluses: boluses,
            carbs: carbs,
            tempBasals: tempBasals,
            targetOverrides: overrides,
            exerciseWindows: exercises,
            detectedDosingMode: detectedMode
        )
    }

    private func performGET(
        baseURL: URL,
        path: String,
        queryItems: [URLQueryItem],
        credentials: NightscoutCredentials
    ) async throws -> Data {
        guard var comps = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw ClientError.invalidURL
        }
        var items = queryItems
        let token = credentials.apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            items.append(URLQueryItem(name: "token", value: token))
        }
        comps.queryItems = items
        guard let url = comps.url else { throw ClientError.invalidURL }

        var request = URLRequest(url: url)
        request.timeoutInterval = 50
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let secret = credentials.apiSecretPlaintext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !secret.isEmpty {
            request.setValue(Self.sha1Hex(Data(secret.utf8)), forHTTPHeaderField: "api-secret")
        }

        let maxAttempts = 5
        var lastError: Error?
        for attempt in 1...maxAttempts {
            do {
                let (data, response) = try await fetchData(for: request)
                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 401 || http.statusCode == 403 {
                        throw ClientError.unauthorized
                    }
                    if !(200...299).contains(http.statusCode) {
                        throw ClientError.httpError(http.statusCode)
                    }
                }
                return data
            } catch let err as ClientError {
                switch err {
                case .httpError(let code) where Self.isRetryableHTTPStatus(code):
                    lastError = err
                default:
                    throw err
                }
            } catch {
                lastError = error
            }
            if attempt < maxAttempts {
                // Exponential backoff: 2s, 4s, 8s, 16s (30s total) for transient 408/429/5xx or network blips
                let delaySeconds = UInt64(1 << (attempt - 1)) * 2
                try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            }
        }
        throw lastError ?? ClientError.httpError(503)
    }

    private func fetchData(for request: URLRequest) async throws -> (Data, URLResponse) {
        #if canImport(FoundationNetworking)
        return try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, let response {
                    continuation.resume(returning: (data, response))
                } else {
                    continuation.resume(throwing: ClientError.httpError(503))
                }
            }
            task.resume()
        }
        #else
        return try await session.data(for: request)
        #endif
    }

    static func isRetryableHTTPStatus(_ code: Int) -> Bool {
        code == 408 || code == 429 || (500...599).contains(code)
    }

    static func sha1Hex(_ input: Data) -> String {
        #if canImport(CryptoKit)
        let digest = Insecure.SHA1.hash(data: input)
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        return sha1HexPureSwift(input)
        #endif
    }

    /// Dependency-free FIPS 180-4 SHA-1 implementation for non-Apple platforms (Linux).
    static func sha1HexPureSwift(_ input: Data) -> String {
        var bytes = [UInt8](input)
        let bitLength = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 {
            bytes.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: bitLength >> shift))
        }

        var h0: UInt32 = 0x6745_2301
        var h1: UInt32 = 0xefcd_ab89
        var h2: UInt32 = 0x98ba_dcfe
        var h3: UInt32 = 0x1032_5476
        var h4: UInt32 = 0xc3d2_e1f0

        var w = [UInt32](repeating: 0, count: 80)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let b = chunkStart + i * 4
                w[i] = (UInt32(bytes[b]) << 24)
                    | (UInt32(bytes[b + 1]) << 16)
                    | (UInt32(bytes[b + 2]) << 8)
                    | UInt32(bytes[b + 3])
            }
            for i in 16..<80 {
                let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
                w[i] = (x << 1) | (x >> 31)
            }

            var a = h0, b = h1, c = h2, d = h3, e = h4
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch i {
                case 0..<20:
                    f = (b & c) | ((~b) & d)
                    k = 0x5a82_7999
                case 20..<40:
                    f = b ^ c ^ d
                    k = 0x6ed9_eba1
                case 40..<60:
                    f = (b & c) | (b & d) | (c & d)
                    k = 0x8f1b_bcdc
                default:
                    f = b ^ c ^ d
                    k = 0xca62_c1d6
                }
                let temp = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[i]
                e = d
                d = c
                c = (b << 30) | (b >> 2)
                b = a
                a = temp
            }

            h0 &+= a
            h1 &+= b
            h2 &+= c
            h3 &+= d
            h4 &+= e
        }

        return [h0, h1, h2, h3, h4].map { String(format: "%08x", $0) }.joined()
    }

    // MARK: - Nightscout JSON Parsers

    public static func parseProfiles(from data: Data) throws -> [HistoricalProfileVersion] {
        try parseProfilesWithActive(from: data).0
    }

    public static func parseProfilesWithActive(from data: Data) throws -> ([HistoricalProfileVersion], HistoricalProfileVersion?) {
        guard let rawArray = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw ClientError.malformedPayload("profile.json is not an array")
        }

        var versions: [HistoricalProfileVersion] = []
        var firstParsed: HistoricalProfileVersion?

        for (idx, doc) in rawArray.enumerated() {
            guard let store = doc["store"] as? [String: Any], !store.isEmpty else { continue }
            let defaultName = (doc["defaultProfile"] as? String) ?? store.keys.sorted().first ?? "Default"
            let activeDict = (store[defaultName] as? [String: Any]) ?? (store.values.first as? [String: Any]) ?? [:]

            let unitsStr = (activeDict["units"] as? String) ?? (doc["units"] as? String)
            let unit = BGUnit.fromNightscout(unitsStr)
            let rawTZ = (activeDict["timezone"] as? String) ?? TimeZone.current.identifier
            let normTZ = rawTZ.hasPrefix("ETC/") ? "Etc/" + rawTZ.dropFirst(4) : rawTZ
            let tzID: String = {
                // Loop uploads fixed POSIX "ETC/GMT-X" strings instead of geographic IANA zones (losing DST transitions).
                // When the fixed offset matches the device's current IANA timezone offset, use the device's DST-aware IANA zone.
                if normTZ.uppercased().hasPrefix("ETC/GMT"),
                   let etcZone = TimeZone(identifier: normTZ),
                   etcZone.secondsFromGMT() == TimeZone.current.secondsFromGMT() {
                    return TimeZone.current.identifier
                }
                return normTZ
            }()

            let effTS: TimeInterval = {
                if let cAt = doc["created_at"] as? String, let ts = parseISOTimestamp(cAt) {
                    return ts
                }
                if let mills = doubleFromAny(doc["mills"]), mills > 1e11 {
                    return mills / 1000.0
                }
                if let sDate = doc["startDate"] as? String, let ts = parseISOTimestamp(sDate) {
                    return ts
                }
                return 0.0
            }()

            let basal = parseScheduleList(activeDict["basal"], convertUnit: nil)
            let isf = parseScheduleList(activeDict["sens"], convertUnit: unit)
            let cr = parseScheduleList(activeDict["carbratio"], convertUnit: nil)
            let targets = parseTargetList(
                lowRaw: activeDict["target_low"],
                highRaw: activeDict["target_high"],
                unit: unit
            )

            let parsed = HistoricalProfileVersion(
                effectiveTimestamp: effTS,
                profileName: defaultName,
                timeZoneIdentifier: tzID,
                units: unit,
                basalSchedule: basal,
                isfSchedule: isf,
                carbRatioSchedule: cr,
                targetSchedule: targets
            )
            if idx == 0 || firstParsed == nil {
                firstParsed = parsed
            }
            versions.append(parsed)
        }

        let sorted = versions.sorted { $0.effectiveTimestamp < $1.effectiveTimestamp }
        return (sorted, firstParsed ?? sorted.last)
    }

    public static func parseCGM(from data: Data) throws -> [CGMSample] {
        guard let rawArray = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw ClientError.malformedPayload("entries/sgv.json is not an array")
        }
        var samples: [CGMSample] = []
        samples.reserveCapacity(rawArray.count)
        for item in rawArray {
            guard let sgv = doubleFromAny(item["sgv"]), sgv >= 30.0, sgv <= 500.0 else { continue }
            let ts: TimeInterval? = {
                if let dateMillis = doubleFromAny(item["date"]), dateMillis > 1e11 {
                    return dateMillis / 1000.0
                }
                if let dateStr = item["dateString"] as? String {
                    return parseISOTimestamp(dateStr)
                }
                return nil
            }()
            if let validTS = ts {
                samples.append(CGMSample(timestamp: validTS, sgvMgdL: sgv))
            }
        }
        return samples.sorted { $0.timestamp < $1.timestamp }
    }

    public static func parseTreatments(
        from data: Data,
        fallbackUnit: BGUnit
    ) throws -> ([BolusEvent], [CarbEvent], [TempBasalEvent], [TargetOverrideEvent]) {
        let (b, c, tb, ov, _) = try parseTreatmentsFull(from: data, fallbackUnit: fallbackUnit)
        return (b, c, tb, ov)
    }

    public static func parseTreatmentsFull(
        from data: Data,
        fallbackUnit: BGUnit
    ) throws -> ([BolusEvent], [CarbEvent], [TempBasalEvent], [TargetOverrideEvent], [ExerciseWindowEvent]) {
        guard let rawArray = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw ClientError.malformedPayload("treatments.json is not an array")
        }

        var boluses: [BolusEvent] = []
        var carbs: [CarbEvent] = []
        var tempBasals: [TempBasalEvent] = []
        var rawOverrides: [TargetOverrideEvent] = []
        var exercises: [ExerciseWindowEvent] = []

        let exerciseWords = ["run", "walk", "play", "exercise", "activity"]

        for tr in rawArray {
            let ts: TimeInterval? = {
                // Prioritize created_at (canonical UTC ISO8601 in Nightscout) before timestamp
                if let createdStr = tr["created_at"] as? String, let parsed = parseISOTimestamp(createdStr) {
                    return parsed
                }
                if let tsStr = tr["timestamp"] as? String, let parsed = parseISOTimestamp(tsStr) {
                    return parsed
                }
                if let mills = doubleFromAny(tr["mills"]), mills > 1e11 {
                    return mills / 1000.0
                }
                return nil
            }()
            guard let validTS = ts else { continue }

            let eventType = (tr["eventType"] as? String) ?? ""

            if let ins = doubleFromAny(tr["insulin"]), ins > 0.0 {
                let auto = (tr["automatic"] as? Bool) == true || eventType.lowercased().contains("smb")
                boluses.append(BolusEvent(timestamp: validTS, units: ins, isAutomatic: auto))
            }

            if let cGrams = doubleFromAny(tr["carbs"]), cGrams > 0.0 {
                let absMin = doubleFromAny(tr["absorptionTime"]) ?? 180.0
                let absSec = absMin > 1000.0 ? absMin : absMin * 60.0
                carbs.append(CarbEvent(timestamp: validTS, grams: cGrams, absorptionSeconds: absSec))
            }

            if eventType == "Temp Basal" {
                let rateVal = doubleFromAny(tr["rate"]) ?? doubleFromAny(tr["absolute"])
                if let rate = rateVal {
                    let durMin: Double = {
                        if tr["duration"] == nil { return 30.0 }
                        return doubleFromAny(tr["duration"]) ?? 30.0
                    }()
                    if durMin > 0.0 {
                        tempBasals.append(
                            TempBasalEvent(
                                startTimestamp: validTS,
                                endTimestamp: validTS + durMin * 60.0,
                                rateUnitsPerHour: max(0.0, rate)
                            )
                        )
                    }
                }
            } else if eventType == "Temporary Override" || eventType == "Temporary Target" {
                let durMin = doubleFromAny(tr["duration"]) ?? 0.0
                if durMin > 0.5 {
                    let scale = doubleFromAny(tr["insulinNeedsScaleFactor"]) ?? 1.0
                    let reason = (tr["reason"] as? String) ?? ""
                    let lowerReason = reason.lowercased()
                    if scale < 0.95 || exerciseWords.contains(where: { lowerReason.contains($0) }) {
                        exercises.append(
                            ExerciseWindowEvent(
                                startTimestamp: validTS,
                                endTimestamp: validTS + durMin * 60.0
                            )
                        )
                    }

                    var loVal: Double?
                    var hiVal: Double?
                    if let crArr = tr["correctionRange"] as? [Any], crArr.count == 2 {
                        loVal = doubleFromAny(crArr[0])
                        hiVal = doubleFromAny(crArr[1])
                    } else {
                        loVal = doubleFromAny(tr["targetBottom"])
                        hiVal = doubleFromAny(tr["targetTop"])
                    }
                    if var lo = loVal, var hi = hiVal, lo > 0, hi > 0 {
                        let trUnits = BGUnit.fromNightscout(tr["units"] as? String)
                        if trUnits == .mmolL || (fallbackUnit == .mmolL && hi < 35.0) || hi < 30.0 {
                            lo *= BGUnit.mmolConversionFactor
                            hi *= BGUnit.mmolConversionFactor
                        }
                        if lo >= 55.0 && hi <= 260.0 && lo <= hi {
                            rawOverrides.append(
                                TargetOverrideEvent(
                                    startTimestamp: validTS,
                                    endTimestamp: validTS + durMin * 60.0,
                                    lowMgdL: lo,
                                    highMgdL: hi,
                                    reason: reason
                                )
                            )
                        }
                    }
                }
            }
        }

        // Truncate superseded overlapping Target Overrides identically to Python reference
        rawOverrides.sort { $0.startTimestamp < $1.startTimestamp }
        var truncatedOverrides: [TargetOverrideEvent] = []
        for i in 0..<rawOverrides.count {
            let s = rawOverrides[i].startTimestamp
            var e = rawOverrides[i].endTimestamp
            if i + 1 < rawOverrides.count && rawOverrides[i + 1].startTimestamp < e {
                e = rawOverrides[i + 1].startTimestamp
            }
            if e > s {
                truncatedOverrides.append(
                    TargetOverrideEvent(
                        startTimestamp: s,
                        endTimestamp: e,
                        lowMgdL: rawOverrides[i].lowMgdL,
                        highMgdL: rawOverrides[i].highMgdL,
                        reason: rawOverrides[i].reason
                    )
                )
            }
        }

        return (
            boluses.sorted { $0.timestamp < $1.timestamp },
            carbs.sorted { $0.timestamp < $1.timestamp },
            tempBasals.sorted { $0.startTimestamp < $1.startTimestamp },
            truncatedOverrides,
            exercises.sorted { $0.startTimestamp < $1.startTimestamp }
        )
    }

    private static func detectDosingMode(from data: Data) -> ClosedLoopDosingMode? {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        for doc in arr {
            if let loop = doc["loop"] as? [String: Any] {
                if loop["automaticBolusApplicationFactor"] != nil {
                    return .automaticBolus
                }
                if let enacted = loop["enacted"] as? [String: Any],
                   let bolusVol = doubleFromAny(enacted["bolusVolume"]), bolusVol > 0 {
                    return .automaticBolus
                }
            }
            if doc["openaps"] != nil {
                return .automaticBolus
            }
        }
        return nil
    }

    private static func parseScheduleList(_ raw: Any?, convertUnit: BGUnit?) -> [ScheduleSegment] {
        guard let list = raw as? [[String: Any]] else { return [] }
        var out: [ScheduleSegment] = []
        for entry in list {
            guard var val = doubleFromAny(entry["value"]) else { continue }
            if let u = convertUnit, u == .mmolL, val < 40.0 {
                val = u.toMgdL(val)
            }
            let (mins, timeStr) = parseScheduleTime(entry)
            out.append(ScheduleSegment(startMinutes: mins, timeString: timeStr, value: val))
        }
        return out.sorted { $0.startMinutes < $1.startMinutes }
    }

    private static func parseTargetList(lowRaw: Any?, highRaw: Any?, unit: BGUnit) -> [TargetScheduleSegment] {
        let lows = parseScheduleList(lowRaw, convertUnit: unit)
        let highs = parseScheduleList(highRaw, convertUnit: unit)
        guard !lows.isEmpty else { return [] }

        return lows.map { loSeg in
            var matchedHigh = loSeg.value + 15.0
            for hiSeg in highs where hiSeg.startMinutes <= loSeg.startMinutes {
                matchedHigh = hiSeg.value
            }
            return TargetScheduleSegment(
                startMinutes: loSeg.startMinutes,
                timeString: loSeg.timeString,
                lowMgdL: loSeg.value,
                highMgdL: max(loSeg.value, matchedHigh)
            )
        }
    }

    private static func parseScheduleTime(_ entry: [String: Any]) -> (Int, String) {
        if let sec = doubleFromAny(entry["timeAsSeconds"]) {
            let mins = max(0, min(1439, Int(sec) / 60))
            return (mins, String(format: "%02d:%02d", mins / 60, mins % 60))
        }
        if let tStr = entry["time"] as? String {
            let parts = tStr.split(separator: ":")
            if parts.count >= 2, let h = Int(parts[0]), let m = Int(parts[1]) {
                let mins = max(0, min(1439, h * 60 + m))
                return (mins, String(format: "%02d:%02d", mins / 60, mins % 60))
            }
        }
        return (0, "00:00")
    }

    private static func doubleFromAny(_ val: Any?) -> Double? {
        switch val {
        case let d as Double: return d
        case let i as Int: return Double(i)
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    private static func parseISOTimestamp(_ raw: String) -> TimeInterval? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: raw) { return d.timeIntervalSince1970 }

        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: raw) { return d.timeIntervalSince1970 }
        return nil
    }
}
