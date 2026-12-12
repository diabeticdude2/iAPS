import Foundation
import UIKit

/// Fork addition (weekly-report branch): PDF report for doctor visits, built from an on-demand report's raw data.
///
/// Pages: summary (time in range, glucose, insulin, carbs, events) · AGP (glucose by time of day, median with
/// 25–75 % and 5–95 % bands) · daily table (calendar days) · lows · settings and settings changes.
/// US Letter; glucose shown in the user's unit (report values are mg/dL). Drawing uses UIGraphicsPDFRenderer, which is safe off the main thread.
enum DoctorPDF {
    static let nameKey = "fork.doctorReport.name"

    private static let page = CGRect(x: 0, y: 0, width: 612, height: 792)
    private static let margin: CGFloat = 40

    // MARK: Entry point

    static func make(from raw: [String: Any], to url: URL) -> Bool {
        let data = ReportData(raw)
        let renderer = UIGraphicsPDFRenderer(bounds: page, format: {
            let f = UIGraphicsPDFRendererFormat()
            f.documentInfo = [
                kCGPDFContextTitle as String: "iAPS Glucose Report",
                kCGPDFContextCreator as String: "iAPS (fork)"
            ]
            return f
        }())
        do {
            try renderer.writePDF(to: url) { context in
                var writer = Writer(context: context, data: data)
                writer.summaryPage()
                writer.agpPage()
                writer.dailyPages()
                writer.lowsAndSettingsPages()
            }
            return true
        } catch {
            warning(.service, "DoctorPDF: could not write \(url.lastPathComponent): \(error)")
            return false
        }
    }

    // MARK: Data prepared from the raw report

    struct Day {
        let date: Date
        var glucose: [Double] = []
        var carbs: Double = 0
        var smb: Double = 0
        var manual: Double = 0
        var tdd: Double?
    }

    struct ReportData {
        let start: Date
        let end: Date
        let glucose: [(Date, Double)]
        let summary: [String: Any]
        let completeness: [String: Any]
        let settings: [String: Any]
        let changes: [[String: Any]]
        let lifetimes: [[String: Any]]
        let events: [String: Any]
        let days: [Day]
        let name: String
        let mmol: Bool

        init(_ raw: [String: Any]) {
            func date(_ v: Any?) -> Date? {
                guard let s = v as? String else { return nil }
                let f = ISO8601DateFormatter()
                f.formatOptions = [.withInternetDateTime]
                if let d = f.date(from: s) { return d }
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return f.date(from: s)
            }
            func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

            let periodStart = date(raw["periodStart"]) ?? Date()
            let periodEnd = date(raw["periodEnd"]) ?? Date()
            let readings: [(Date, Double)] = ((raw["glucose"] as? [[String: Any]]) ?? []).compactMap { row in
                guard let t = date(row["date"]), let g = num(row["glucose"]), g > 0 else { return nil }
                return (t, g)
            }.sorted { $0.0 < $1.0 }
            start = periodStart
            end = periodEnd
            glucose = readings
            summary = (raw["summary"] as? [String: Any]) ?? [:]
            completeness = (raw["completeness"] as? [String: Any]) ?? [:]
            let settingsSection = (raw["settings"] as? [String: Any]) ?? [:]
            settings = (settingsSection["current"] as? [String: Any]) ?? [:]
            changes = (settingsSection["changesDuringPeriod"] as? [[String: Any]]) ?? []
            lifetimes = (raw["podAndSensorLifetimes"] as? [[String: Any]]) ?? []
            events = (raw["eventSummary"] as? [String: Any]) ?? [:]
            name = (UserDefaults.standard.string(forKey: DoctorPDF.nameKey) ?? "").trimmingCharacters(in: .whitespaces)
            mmol = ((raw["glucoseUnits"] as? [String: Any])?["display"] as? String) == "mmol/L"

            // Calendar days
            let cal = Calendar.current
            var byDay: [Date: Day] = [:]
            func day(_ t: Date) -> Date { cal.startOfDay(for: t) }
            var d = cal.startOfDay(for: periodStart)
            while d < periodEnd {
                byDay[d] = Day(date: d)
                d = cal.date(byAdding: .day, value: 1, to: d) ?? periodEnd
            }
            for (t, g) in readings { byDay[day(t), default: Day(date: day(t))].glucose.append(g) }
            for row in (raw["meals"] as? [[String: Any]]) ?? [] {
                guard let t = date(row["actualDate"]) else { continue }
                byDay[day(t), default: Day(date: day(t))].carbs += num(row["carbs"]) ?? 0
            }
            for item in (raw["pumpEvents"] as? [Any]) ?? [] {
                guard let e = item as? [String: Any], let t = date(e["timestamp"]) else { continue }
                let type = e["_type"] as? String ?? e["type"] as? String ?? ""
                guard type == EventType.bolus.rawValue || type == EventType.smb.rawValue else { continue }
                if (e["isExternal"] as? Bool) == true { continue }
                let amount = num(e["amount"]) ?? 0
                if (e["isSMB"] as? Bool) == true || type == EventType.smb.rawValue {
                    byDay[day(t), default: Day(date: day(t))].smb += amount
                } else {
                    byDay[day(t), default: Day(date: day(t))].manual += amount
                }
            }
            for row in (raw["tdd"] as? [[String: Any]]) ?? [] {
                guard let t = date(row["timestamp"]), let v = num(row["tdd"]) else { continue }
                byDay[day(t), default: Day(date: day(t))].tdd = v // rows are oldest first: last one of the day wins
            }
            let firstDay = cal.startOfDay(for: periodStart)
            days = byDay.values.filter { $0.date >= firstDay && $0.date < periodEnd }.sorted { $0.date < $1.date }
        }
    }

    // MARK: Writer

    struct Writer {
        let context: UIGraphicsPDFRendererContext
        let data: ReportData
        var y: CGFloat = 0
        var pageNumber = 0
        private let page = DoctorPDF.page
        private let margin = DoctorPDF.margin

        init(context: UIGraphicsPDFRendererContext, data: ReportData) {
            self.context = context
            self.data = data
        }

        // Colours (print-friendly)
        static let veryLow = UIColor(red: 0.55, green: 0.0, blue: 0.0, alpha: 1)
        static let low = UIColor(red: 0.90, green: 0.20, blue: 0.20, alpha: 1)
        static let inRange = UIColor(red: 0.20, green: 0.65, blue: 0.30, alpha: 1)
        static let high = UIColor(red: 0.98, green: 0.75, blue: 0.20, alpha: 1)
        static let veryHigh = UIColor(red: 0.95, green: 0.50, blue: 0.10, alpha: 1)

        private var width: CGFloat { page.width - 2 * margin }

        // Glucose in the user's unit. Report values are always mg/dL.
        private var unitName: String { data.mmol ? "mmol/L" : "mg/dL" }
        /// A mg/dL value as a number in the user's unit (no unit name).
        private func gv(_ mgdl: Double) -> String {
            data.mmol ? String(format: "%.1f", mgdl * 0.0555) : String(format: "%.0f", mgdl)
        }

        /// A mg/dL report value with the unit name.
        private func gu(_ v: Any?) -> String { num(v).map { gv($0) + " " + unitName } ?? "–" }
        /// Standard thresholds, using the usual mmol/L labels (e.g. 70 -> 3.9, 180 -> 10.0).
        private func t(_ mgdl: Int) -> String {
            guard data.mmol else { return "\(mgdl)" }
            let labels = [54: "3.0", 60: "3.3", 69: "3.8", 70: "3.9", 180: "10.0", 181: "10.1", 250: "13.9"]
            return labels[mgdl] ?? gv(Double(mgdl))
        }

        private func period() -> String {
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = .none
            let days = Int((data.end.timeIntervalSince(data.start) / 86400).rounded())
            return "\(f.string(from: data.start)) – \(f.string(from: data.end)) (\(days) days)"
        }

        mutating func newPage(_ title: String) {
            context.beginPage()
            pageNumber += 1
            y = margin
            let header = "iAPS Glucose Report" + (data.name.isEmpty ? "" : " — \(data.name)")
            text(header, size: 9, color: .darkGray, x: margin, y: y)
            text(period(), size: 9, color: .darkGray, x: margin, y: y, width: width, align: .right)
            y += 16
            text(title, size: 16, bold: true, x: margin, y: y)
            y += 26
            let f = DateFormatter()
            f.dateStyle = .medium
            f.timeStyle = .short
            text(
                "Page \(pageNumber) · Generated \(f.string(from: Date())) from the patient's own iAPS loop app (open-source; not an FDA-cleared report).",
                size: 7, color: .gray, x: margin, y: page.height - margin + 12, width: width
            )
        }

        @discardableResult func text(
            _ s: String, size: CGFloat, bold: Bool = false, color: UIColor = .black,
            x: CGFloat, y: CGFloat, width: CGFloat? = nil, align: NSTextAlignment = .left
        ) -> CGFloat {
            let style = NSMutableParagraphStyle()
            style.alignment = align
            let attributes: [NSAttributedString.Key: Any] = [
                .font: bold ? UIFont.boldSystemFont(ofSize: size) : UIFont.systemFont(ofSize: size),
                .foregroundColor: color,
                .paragraphStyle: style
            ]
            let w = width ?? (page.width - margin - x)
            let rect = (s as NSString).boundingRect(
                with: CGSize(width: w, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin], attributes: attributes, context: nil
            )
            (s as NSString).draw(
                with: CGRect(x: x, y: y, width: w, height: rect.height),
                options: [.usesLineFragmentOrigin],
                attributes: attributes,
                context: nil
            )
            return rect.height
        }

        private func n(_ v: Any?, _ suffix: String = "") -> String {
            switch v {
            case let x as NSNumber: return x.stringValue + suffix
            case let s as String: return s + suffix
            default: return "–"
            }
        }

        private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

        mutating func row(_ label: String, _ value: String, x: CGFloat? = nil, labelWidth: CGFloat = 230) {
            let left = x ?? margin
            let h1 = text(label, size: 10, color: .darkGray, x: left, y: y, width: labelWidth - 6)
            let h2 = text(value, size: 10, bold: true, x: left + labelWidth, y: y, width: width - labelWidth - (left - margin))
            y += max(h1, h2, 12) + 3
        }

        // MARK: Page 1 — summary

        mutating func summaryPage() {
            newPage("Summary")
            let g = (data.summary["glucose"] as? [String: Any]) ?? [:]
            let ins = (data.summary["insulin"] as? [String: Any]) ?? [:]
            let carbs = (data.summary["carbs"] as? [String: Any]) ?? [:]
            let readings = num(g["readings"]) ?? 0
            let expected = num(data.completeness["expectedFiveMinuteSlots"]) ?? 0

            // Time in range bar (left) + numbers (right)
            let bands: [(String, Double, UIColor)] = [
                ("Very high  >\(t(250))", num(g["percentAbove250"]) ?? 0, Self.veryHigh),
                ("High  \(t(181))–\(t(250))", num(g["percent181to250"]) ?? 0, Self.high),
                ("In range  \(t(70))–\(t(180))", num(g["percentInRange70to180"]) ?? 0, Self.inRange),
                ("Low  \(t(54))–\(t(69))", max(0, (num(g["percentBelow70"]) ?? 0) - (num(g["percentBelow54"]) ?? 0)), Self.low),
                ("Very low  <\(t(54))", num(g["percentBelow54"]) ?? 0, Self.veryLow)
            ]
            let barTop = y
            let barHeight: CGFloat = 260
            let barRect = CGRect(x: margin, y: barTop, width: 60, height: barHeight)
            var cursor = barRect.minY
            let total = max(bands.reduce(0) { $0 + $1.1 }, 0.0001)
            // Hours are based on the CGM readings actually recorded (5 min each), not the length of the period.
            let cgmHours = readings * 5 / 60
            let legendStep = barHeight / CGFloat(bands.count)
            for (index, (label, pct, color)) in bands.enumerated() {
                let h = barHeight * CGFloat(pct / total)
                color.setFill()
                UIRectFill(CGRect(x: barRect.minX, y: cursor, width: barRect.width, height: h))
                cursor += h
                // Legend: one fixed row per band with a colour swatch.
                let rowY = barRect.minY + CGFloat(index) * legendStep + legendStep / 2 - 7
                UIRectFill(CGRect(x: barRect.maxX + 10, y: rowY + 2, width: 10, height: 10))
                text(
                    "\(label):  \(String(format: "%.1f", pct)) %  (\(String(format: "%.0f", pct / 100 * cgmHours)) h)",
                    size: 10, x: barRect.maxX + 26, y: rowY, width: 200
                )
            }
            UIColor.black.setStroke()
            UIBezierPath(rect: barRect).stroke()
            text(
                "Targets: in range > 70 %, < \(t(70)) below 4 %, < \(t(54)) below 1 %, > \(t(250)) below 5 % (\(unitName))",
                size: 8,
                color: .gray,
                x: margin,
                y: barTop + barHeight + 6,
                width: 270
            )

            // Right column
            let colX = margin + 290
            y = barTop
            text("Glucose", size: 12, bold: true, x: colX, y: y)
            y += 18
            row("Mean", gu(g["mean"]), x: colX, labelWidth: 110)
            row("GMI", n(g["gmiPercent"], " %"), x: colX, labelWidth: 110)
            row("CV (variability)", n(g["cvPercent"], " %"), x: colX, labelWidth: 110)
            row("SD", gu(g["sd"]), x: colX, labelWidth: 110)
            row("Lowest / highest", "\(num(g["min"]).map { gv($0) } ?? "–") / \(gu(g["max"]))", x: colX, labelWidth: 110)
            row(
                "CGM data",
                expected > 0 ? String(format: "%.0f %% of the time", readings / expected * 100) : "–",
                x: colX,
                labelWidth: 110
            )
            y += 8
            text("Insulin and carbs", size: 12, bold: true, x: colX, y: y)
            y += 18
            let days = max(data.end.timeIntervalSince(data.start) / 86400, 1)
            row("Total daily dose", n(data.summary["tddAveragePerFullDay"], " U/day avg"), x: colX, labelWidth: 110)
            row("Auto boluses (SMB)", String(format: "%.1f U/day", (num(ins["smbUnits"]) ?? 0) / days), x: colX, labelWidth: 110)
            row("Manual boluses", String(
                format: "%.1f U/day (%@ total)",
                (num(ins["manualBolusUnits"]) ?? 0) / days,
                n(ins["manualBolusCount"])
            ), x: colX, labelWidth: 110)
            row("Carbs entered", String(format: "%.0f g/day", (num(carbs["total"]) ?? 0) / days), x: colX, labelWidth: 110)

            y = max(y, barTop + barHeight + 30) + 10
            text("Events", size: 12, bold: true, x: margin, y: y)
            y += 18
            let lows = (data.summary["lows"] as? [[String: Any]]) ?? []
            let severe = lows.filter { (num($0["nadir"]) ?? 100) < 54 }.count
            row("Lows (< \(t(70)) for 15 min+ or < \(t(60)))", "\(lows.count)  (of which below \(t(54)): \(severe))")
            row(
                "Long highs (> \(t(180)) for 2 h+ or > \(t(250)))",
                "\(((data.summary["highs"] as? [[String: Any]]) ?? []).count)"
            )
            let rescueCount = Int(num(data.events["rescueCarbsCount"]) ?? 0)
            row("Rescue carbs", "\(rescueCount) \(rescueCount == 1 ? "time" : "times"), \(n(data.events["rescueCarbsGrams"])) g")
            let pods = data.lifetimes.filter { ($0["kind"] as? String) == "pod" }.compactMap { num($0["hours"]) }
            let sensors = data.lifetimes.filter { ($0["kind"] as? String) == "sensor" }.compactMap { num($0["hours"]) }
            func avg(_ a: [Double]) -> String { a
                .isEmpty ? "–" : String(format: "%.0f h average", a.reduce(0, +) / Double(a.count)) }
            row("Pod changes logged", "\(data.lifetimes.filter { ($0["kind"] as? String) == "pod" }.count)  (\(avg(pods)))")
            row(
                "Sensor changes logged",
                "\(data.lifetimes.filter { ($0["kind"] as? String) == "sensor" }.count)  (\(avg(sensors)))"
            )
            let problems = (data.events["equipmentProblems"] as? [String: Any]) ?? [:]
            row(
                "Equipment problems",
                problems.isEmpty ? "none logged"
                    : problems.sorted { $0.key < $1.key }.map { "\($0.key) \(n($0.value))" }.joined(separator: ", ")
            )
            row(
                "Loop runs",
                "\(n(data.completeness["loopRunsSucceeded"])) succeeded, \(n(data.completeness["loopRunsFailed"])) failed"
            )
        }

        // MARK: Page 2 — AGP

        mutating func agpPage() {
            newPage("Glucose by time of day (AGP)")
            text(
                "All days overlaid. Line = median; dark band = 25–75 %; light band = 5–95 %. Green lines = \(t(70)) and \(t(180)) \(unitName).",
                size: 9,
                color: .darkGray,
                x: margin,
                y: y,
                width: width
            )
            y += 22
            let chart = CGRect(x: margin + 30, y: y, width: width - 30, height: 330)
            let yMin = 40.0, yMax = 350.0
            func py(_ v: Double) -> CGFloat {
                chart.maxY - CGFloat((min(max(v, yMin), yMax) - yMin) / (yMax - yMin)) * chart.height
            }
            func px(_ minute: Double) -> CGFloat { chart.minX + CGFloat(minute / 1440) * chart.width }

            // 15-minute bins by time of day
            let cal = Calendar.current
            var bins = Array(repeating: [Double](), count: 96)
            for (t, g) in data.glucose {
                let c = cal.dateComponents([.hour, .minute], from: t)
                bins[((c.hour ?? 0) * 60 + (c.minute ?? 0)) / 15].append(g)
            }
            func pct(_ values: [Double], _ p: Double) -> Double {
                let s = values.sorted()
                let i = p * Double(s.count - 1)
                let lo = Int(i), hi = min(lo + 1, s.count - 1)
                return s[lo] + (s[hi] - s[lo]) * (i - Double(lo))
            }
            let points: [(Double, [Double])] = bins.enumerated().compactMap { index, values in
                guard values.count >= 3 else { return nil }
                return (Double(index) * 15 + 7.5, [0.05, 0.25, 0.5, 0.75, 0.95].map { pct(values, $0) })
            }

            // Axes and grid
            UIColor(white: 0.9, alpha: 1).setStroke()
            // Grid lines in the user's unit: every 50 mg/dL, or every 3 mmol/L
            let gridLines: [(Double, String)] = data.mmol
                ? stride(from: 3.0, through: 18.0, by: 3.0).map { ($0 / 0.0555, String(format: "%.0f", $0)) }
                : stride(from: 50.0, through: 350.0, by: 50.0).map { ($0, "\(Int($0))") }
            for (v, label) in gridLines {
                let path = UIBezierPath()
                path.move(to: CGPoint(x: chart.minX, y: py(v)))
                path.addLine(to: CGPoint(x: chart.maxX, y: py(v)))
                path.stroke()
                text(label, size: 7, color: .gray, x: margin, y: py(v) - 5, width: 26, align: .right)
            }
            for h in stride(from: 0, through: 24, by: 3) {
                let x = px(Double(h) * 60)
                text(
                    h == 24 ? "12a" : (h == 0 ? "12a" : (h < 12 ? "\(h)a" : (h == 12 ? "12p" : "\(h - 12)p"))),
                    size: 7,
                    color: .gray,
                    x: x - 10,
                    y: chart.maxY + 4,
                    width: 20,
                    align: .center
                )
            }
            func band(_ lo: Int, _ hi: Int, _ color: UIColor) {
                guard points.count > 1 else { return }
                let path = UIBezierPath()
                path.move(to: CGPoint(x: px(points[0].0), y: py(points[0].1[hi])))
                for p in points.dropFirst() { path.addLine(to: CGPoint(x: px(p.0), y: py(p.1[hi]))) }
                for p in points.reversed() { path.addLine(to: CGPoint(x: px(p.0), y: py(p.1[lo]))) }
                path.close()
                color.setFill()
                path.fill()
            }
            band(0, 4, UIColor(red: 0.6, green: 0.7, blue: 0.9, alpha: 0.35))
            band(1, 3, UIColor(red: 0.3, green: 0.45, blue: 0.8, alpha: 0.45))
            if points.count > 1 {
                let median = UIBezierPath()
                median.lineWidth = 2
                median.move(to: CGPoint(x: px(points[0].0), y: py(points[0].1[2])))
                for p in points.dropFirst() { median.addLine(to: CGPoint(x: px(p.0), y: py(p.1[2]))) }
                UIColor(red: 0.1, green: 0.2, blue: 0.5, alpha: 1).setStroke()
                median.stroke()
            } else {
                text(
                    "Not enough glucose data for a time-of-day profile.",
                    size: 10,
                    color: .gray,
                    x: chart.minX + 10,
                    y: chart.midY,
                    width: chart.width - 20
                )
            }
            for v in [70.0, 180.0] {
                let path = UIBezierPath()
                path.lineWidth = 1.2
                path.move(to: CGPoint(x: chart.minX, y: py(v)))
                path.addLine(to: CGPoint(x: chart.maxX, y: py(v)))
                Self.inRange.setStroke()
                path.stroke()
            }
            UIColor.gray.setStroke()
            UIBezierPath(rect: chart).stroke()
            y = chart.maxY + 24

            // By hour table: % low / % high
            let byHour = (data.summary["byHour"] as? [[String: Any]]) ?? []
            text("Share of readings below \(t(70)) / above \(t(180)) \(unitName), by hour", size: 11, bold: true, x: margin, y: y)
            y += 16
            let colW = width / 12
            for (i, h) in byHour.enumerated() {
                let col = CGFloat(i % 12), line = CGFloat(i / 12)
                let hour = num(h["hour"]).map { Int($0) } ?? i
                text(
                    "\(hour):00\n\(n(h["percentBelow70"]))% / \(n(h["percentAbove180"]))%",
                    size: 7,
                    x: margin + col * colW,
                    y: y + line * 26,
                    width: colW,
                    align: .center
                )
            }
            y += 56
        }

        // MARK: Daily table

        mutating func dailyPages() {
            let headers = [
                "Date",
                "In range",
                "<\(t(70))",
                "<\(t(54))",
                ">\(t(180))",
                "Mean",
                "Min",
                "Max",
                "Carbs g",
                "SMB U",
                "Bolus U",
                "TDD U"
            ]
            let widths: [CGFloat] = [70, 44, 36, 36, 38, 38, 32, 32, 44, 40, 42, 40]
            let f = DateFormatter()
            f.dateFormat = "EEE MMM d"
            func header() {
                var x = margin
                for (h, w) in zip(headers, widths) {
                    text(h, size: 8, bold: true, x: x, y: y, width: w, align: h == "Date" ? .left : .right)
                    x += w
                }
                y += 14
            }
            newPage("Daily summary")
            header()
            for (index, day) in data.days.enumerated() {
                if y > page.height - margin - 24 {
                    newPage("Daily summary (continued)")
                    header()
                }
                let g = day.glucose
                let count = Double(max(g.count, 1))
                func p(_ c: Int) -> String { g.isEmpty ? "–" : String(format: "%.0f%%", Double(c) / count * 100) }
                let values = [
                    f.string(from: day.date),
                    p(g.filter { $0 >= 70 && $0 <= 180 }.count),
                    p(g.filter { $0 < 70 }.count),
                    p(g.filter { $0 < 54 }.count),
                    p(g.filter { $0 > 180 }.count),
                    g.isEmpty ? "–" : gv(g.reduce(0, +) / count),
                    g.min().map { gv($0) } ?? "–",
                    g.max().map { gv($0) } ?? "–",
                    String(format: "%.0f", day.carbs),
                    String(format: "%.1f", day.smb),
                    String(format: "%.1f", day.manual),
                    day.tdd.map { String(format: "%.1f", $0) } ?? "–"
                ]
                if index % 2 == 1 {
                    UIColor(white: 0.95, alpha: 1).setFill()
                    UIRectFill(CGRect(x: margin, y: y - 1, width: widths.reduce(0, +), height: 13))
                }
                var x = margin
                for (i, (v, w)) in zip(values, widths).enumerated() {
                    text(v, size: 8, x: x, y: y, width: w, align: i == 0 ? .left : .right)
                    x += w
                }
                y += 13
            }
            y += 8
            text(
                "Days run midnight to midnight. TDD = the loop's total daily dose at the end of the day. A day with little CGM data shows wide swings — check the In range column against the CGM data share on page 1.",
                size: 7,
                color: .gray,
                x: margin,
                y: y,
                width: width
            )
        }

        // MARK: Lows, settings, changes

        mutating func lowsAndSettingsPages() {
            newPage("Lows and settings")
            let lows = (data.summary["lows"] as? [[String: Any]]) ?? []
            text("Lows (\(lows.count))", size: 12, bold: true, x: margin, y: y)
            y += 18
            if lows.isEmpty {
                text(
                    "No lows below \(t(70)) lasting 15 minutes or more, and none below \(t(60)).",
                    size: 10,
                    color: .darkGray,
                    x: margin,
                    y: y
                )
                y += 16
            }
            let f = DateFormatter()
            f.dateFormat = "EEE MMM d, h:mm a"
            let isoIn = ISO8601DateFormatter()
            isoIn.formatOptions = [.withInternetDateTime]
            for low in lows.prefix(25) {
                ensureSpace(16, "Lows (continued)")
                let start = (low["start"] as? String).flatMap { isoIn.date(from: $0) }
                text(
                    "\(start.map { f.string(from: $0) } ?? "–")   lowest \(gu(low["nadir"]))   \(n(low["minutes"])) min",
                    size: 9, bold: true, x: margin, y: y
                )
                y += 13
                eventNotes(low["notes"])
            }
            if lows.count > 25 {
                text("… and \(lows.count - 25) more (see the full report file).", size: 9, color: .gray, x: margin, y: y)
                y += 13
            }

            let highs = (data.summary["highs"] as? [[String: Any]]) ?? []
            y += 10
            ensureSpace(40, "Highs")
            text(
                "Long highs (\(highs.count)) — above \(t(180)) for 2 h+ or above \(t(250)) \(unitName)",
                size: 12,
                bold: true,
                x: margin,
                y: y
            )
            y += 18
            if highs.isEmpty {
                text("None.", size: 10, color: .darkGray, x: margin, y: y)
                y += 16
            }
            for high in highs.prefix(25) {
                ensureSpace(16, "Highs (continued)")
                let start = (high["start"] as? String).flatMap { isoIn.date(from: $0) }
                text(
                    "\(start.map { f.string(from: $0) } ?? "–")   highest \(gu(high["max"]))   \(n(high["minutes"])) min",
                    size: 9, bold: true, x: margin, y: y
                )
                y += 13
                eventNotes(high["notes"])
            }
            if highs.count > 25 {
                text("… and \(highs.count - 25) more (see the full report file).", size: 9, color: .gray, x: margin, y: y)
                y += 13
            }
            y += 12
            settingsSection()
        }

        /// Notes logged from 3 h before an event until 1 h after it ended (meals, rescue carbs, problems, site changes, notes).
        private mutating func eventNotes(_ value: Any?) {
            let lines = (value as? [String]) ?? []
            if lines.isEmpty {
                text("No notes logged around this time.", size: 8, color: .gray, x: margin + 14, y: y)
                y += 11
            }
            for line in lines.prefix(8) {
                ensureSpace(12, "Notes (continued)")
                y += text("• \(line)", size: 8, color: .darkGray, x: margin + 14, y: y, width: page.width - 2 * margin - 14) + 1
            }
            y += 4
        }

        private mutating func ensureSpace(_ h: CGFloat, _ title: String) {
            if y + h > page.height - margin - 10 { newPage(title) }
        }

        private func file(_ name: String) -> Any? { data.settings[name] }

        private func time(_ minutes: Any?, start: Any?) -> String {
            if let s = start as? String { return String(s.prefix(5)) }
            if let m = num(minutes) { return String(format: "%02d:%02d", Int(m) / 60, Int(m) % 60) }
            return "–"
        }

        mutating func settingsSection() {
            ensureSpace(120, "Settings")
            text("Current settings", size: 12, bold: true, x: margin, y: y)
            y += 18

            // Schedules side by side
            let colW = width / 4
            let top = y
            var bottom = y
            func column(_ index: Int, _ title: String, _ lines: [String]) {
                var cy = top
                text(title, size: 9, bold: true, x: margin + CGFloat(index) * colW, y: cy, width: colW - 6)
                cy += 13
                for line in lines.prefix(30) {
                    text(line, size: 8, x: margin + CGFloat(index) * colW, y: cy, width: colW - 6)
                    cy += 11
                }
                bottom = max(bottom, cy)
            }
            let basal = ((file(OpenAPS.Settings.basalProfile) as? [[String: Any]]) ?? []).map {
                "\(time($0["minutes"], start: $0["start"]))   \(n($0["rate"])) U/h"
            }
            let isfFile = file(OpenAPS.Settings.insulinSensitivities) as? [String: Any]
            let isfUnits = (isfFile?["units"] as? String) ?? "mg/dL"
            let isf = ((isfFile?["sensitivities"] as? [[String: Any]]) ?? [])
                .map {
                    "\(time($0["offset"], start: $0["start"]))   \(n($0["sensitivity"])) \(isfUnits)/U"
                }
            let cr = (((file(OpenAPS.Settings.carbRatios) as? [String: Any])?["schedule"] as? [[String: Any]]) ?? []).map {
                "\(time($0["offset"], start: $0["start"]))   1 U : \(n($0["ratio"])) g"
            }
            let targetFile = file(OpenAPS.Settings.bgTargets) as? [String: Any]
            let targetUnits = (targetFile?["units"] as? String) ?? "mg/dL"
            let targets = ((targetFile?["targets"] as? [[String: Any]]) ?? []).map {
                "\(time($0["offset"], start: $0["start"]))   \(n($0["low"]))–\(n($0["high"])) \(targetUnits)"
            }
            column(0, "Basal rates", basal.isEmpty ? ["–"] : basal)
            column(1, "Insulin sensitivity (ISF)", isf.isEmpty ? ["–"] : isf)
            column(2, "Carb ratios", cr.isEmpty ? ["–"] : cr)
            column(3, "Targets", targets.isEmpty ? ["–"] : targets)
            y = bottom + 12

            ensureSpace(140, "Settings (continued)")
            let pump = (file(OpenAPS.Settings.settings) as? [String: Any]) ?? [:]
            let prefs = (file(OpenAPS.Settings.preferences) as? [String: Any]) ?? [:]
            let fa = (file(OpenAPS.FreeAPS.settings) as? [String: Any]) ?? [:]
            text("Limits and algorithm", size: 11, bold: true, x: margin, y: y)
            y += 16
            let half = width / 2
            let rowsLeft: [(String, String)] = [
                ("Max IOB", n(prefs["max_iob"], " U")),
                ("Max basal", n(pump["maxBasal"], " U/h")),
                ("Max bolus", n(pump["maxBolus"], " U")),
                ("Insulin action (DIA)", n(pump["insulinActionCurve"], " h")),
                ("Closed loop", n(fa["closedLoop"])),
                ("SMB enabled", n(prefs["enableSMB_always"]))
            ]
            let rowsRight: [(String, String)] = [
                ("Auto ISF", n(fa["autoisf"])),
                ("Auto ISF min / max", "\(n(fa["autoisf_min"])) / \(n(fa["autoisf_max"]))"),
                ("BG accel / brake weight", "\(n(fa["bgAccelISFweight"])) / \(n(fa["bgBrakeISFweight"]))"),
                ("Higher / lower BG weight", "\(n(fa["higherISFrangeWeight"])) / \(n(fa["lowerISFrangeWeight"]))"),
                ("Post-meal weight", n(fa["postMealISFweight"])),
                ("SMB delivery ratio min / max", "\(n(fa["smbDeliveryRatioMin"])) / \(n(fa["smbDeliveryRatioMax"]))")
            ]
            let start = y
            for (l, v) in rowsLeft { row(l, v, x: margin, labelWidth: 120) }
            let leftEnd = y
            y = start
            for (l, v) in rowsRight { row(l, v, x: margin + half, labelWidth: 150) }
            y = max(leftEnd, y) + 12

            ensureSpace(60, "Settings changes")
            text("Settings changes in this period (\(data.changes.count))", size: 11, bold: true, x: margin, y: y)
            y += 16
            if data.changes.isEmpty {
                text("None recorded.", size: 9, color: .darkGray, x: margin, y: y)
                y += 13
            }
            let isoIn = ISO8601DateFormatter()
            isoIn.formatOptions = [.withInternetDateTime]
            let f = DateFormatter()
            f.dateFormat = "MMM d, h:mm a"
            for change in data.changes {
                ensureSpace(14, "Settings changes (continued)")
                let at = (change["at"] as? String).flatMap { isoIn.date(from: $0) }
                let key = (change["key"] as? String).map { $0.isEmpty ? "(whole file)" : $0 } ?? ""
                func short(_ v: Any?) -> String {
                    let s: String
                    if let v, JSONSerialization.isValidJSONObject([v]),
                       let d = try? JSONSerialization.data(withJSONObject: [v]), let t = String(data: d, encoding: .utf8)
                    { s = String(t.dropFirst().dropLast()) } else { s = "–" }
                    return s.count > 40 ? String(s.prefix(40)) + "…" : s
                }
                text(
                    "\(at.map { f.string(from: $0) } ?? "–")   \(key):  \(short(change["before"])) → \(short(change["after"]))",
                    size: 8,
                    x: margin,
                    y: y,
                    width: width
                )
                y += 12
            }
        }
    }
}
