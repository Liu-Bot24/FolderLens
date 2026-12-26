import AppKit
import FolderLensCore

@MainActor
final class AdvancedEditor: NSObject {
    let stack = NSStackView()
    var fields: [FilterField:(NSTextField,NSTextField)] = [:]
    var shapes = [NSButton]()
    private var retained: [FilterField:Bounds] = [:]
    private var shortcuts: [() -> Void] = []
    private let calendar = Calendar.current
    private let format: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    func shortcut(_ apply: @escaping (Date,Date) -> Void) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.addItems(withTitles: ["快捷日期","今天","最近 7 天","最近 30 天","本月"])
        for i in 1...4 {
            guard let item = button.item(at:i) else { continue }
            item.target = self
            item.action = #selector(pick)
            item.tag = shortcuts.count
            shortcuts.append { [weak self] in
                guard let self else { return }
                let end = calendar.startOfDay(for: Date())
                let start = i == 4 ? calendar.dateInterval(of:.month,for:end)?.start
                    : calendar.date(byAdding:.day,value: -[0,0,6,29][i],to:end)
                if let start { apply(start,end) }
            }
        }
        return button
    }

    @objc private func pick(_ sender: NSMenuItem) { shortcuts[sender.tag]() }

    func configure(_ query: FileQuery) -> String? {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        retained = query.filter.advanced ?? [:]
        for key in FilterField.allCases where key.visible(query.category) {
            let value = retained.removeValue(forKey:key) ?? Bounds()
            let a = NSTextField(), b = NSTextField()
            fields[key] = (a,b)
            let label = NSTextField(labelWithString:key.rawValue)
            label.widthAnchor.constraint(equalToConstant:90).isActive = true
            let row = NSStackView(views:[label,a])
            row.widthAnchor.constraint(equalToConstant:340).isActive = true
            for field in [a,b] {
                field.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            }
            if key.codec {
                a.placeholderString = key == .audio ? "如 AAC, MP3" : "如 H.264, HEVC"
                a.stringValue = value.choices.sorted().joined(separator:", ")
            } else {
                row.addArrangedSubview(b)
                a.widthAnchor.constraint(equalTo:b.widthAnchor).isActive = true
                if key.date {
                    a.placeholderString = "yyyy-MM-dd"
                    b.placeholderString = "yyyy-MM-dd"
                    if let low = value.low { a.stringValue = format.string(from: Date(timeIntervalSince1970:low)) }
                    if let high = value.high { b.stringValue = format.string(from:Date(timeIntervalSince1970:high-1)) }
                    stack.addArrangedSubview(shortcut { [weak self] from,to in
                        a.stringValue = self?.format.string(from:from) ?? ""
                        b.stringValue = self?.format.string(from:to) ?? ""
                    })
                } else {
                    a.placeholderString = "最小"
                    b.placeholderString = "最大"
                    if let low = value.low { a.stringValue = String(low) }
                    if let high = value.high { b.stringValue = String(high) }
                }
            }
            stack.addArrangedSubview(row)
            if key == .ratio {
                shapes = ["横向","正方形","竖向"].map {
                    let button = NSButton(checkboxWithTitle:$0,target:nil,action:nil)
                    button.state = value.choices.contains($0) ? .on : .off
                    return button
                }
                stack.addArrangedSubview(NSStackView(views:shapes))
            }
        }
        stack.addArrangedSubview(NSTextField(labelWithString:"日期含首尾两天。编码可用逗号分隔。"))
        return retained.isEmpty ? nil : "仍生效（当前分类隐藏）" + retained.keys.map(\.rawValue).sorted().joined(separator:"、")
    }

    func read() throws -> [FilterField:Bounds]? {
        var result = retained
        for (key,(a,b)) in fields {
            func number(_ field: NSTextField, end: Bool = false) throws -> Double? {
                let s = field.stringValue.trimmingCharacters(in:.whitespaces)
                if s.isEmpty { return nil }
                if key.date {
                    guard let d = format.date(from:s), format.string(from:d) == s,
                          let interval = calendar.dateInterval(of:.day,for:d) else { throw ReadingError("日期请使用 yyyy-MM-dd") }
                    return (end ? interval.end : interval.start).timeIntervalSince1970
                }
                guard let n = Double(s) else { throw ReadingError("请输入有效的\(key.rawValue)") }
                return n
            }
            var bounds = Bounds()
            if key.codec {
                bounds.choices = Set(a.stringValue.components(separatedBy:CharacterSet(charactersIn:",，、"))
                    .map { $0.trimmingCharacters(in:.whitespaces) }.filter { !$0.isEmpty })
            } else {
                bounds.low = try number(a)
                bounds.high = try number(b,end:true)
                if key == .ratio { bounds.choices = Set(shapes.filter { $0.state == .on }.map(\.title)) }
            }
            try bounds.validate(key)
            if bounds != Bounds() { result[key] = bounds }
        }
        return result.isEmpty ? nil : result
    }
}
