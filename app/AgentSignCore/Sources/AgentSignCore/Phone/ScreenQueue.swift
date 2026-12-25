import Foundation

/// The one place for what opens over the home screen. iOS drops a sheet or an alert that opens while
/// another one is still there, so each waits for the one before it to be gone.
///
/// A new sheet never replaces the open one, and a sheet that is done closes only itself.
public struct ScreenQueue<Sheet: Identifiable, Notice> {
    /// The sheet on the screen.
    public private(set) var sheet: Sheet?
    /// The notice on the screen. Never while a sheet is open.
    public private(set) var notice: Notice?
    private var sheets: [Sheet] = []
    private var notices: [Notice] = []
    /// A sheet or a notice still moves away.
    private var isClosing = false

    public init() {}

    /// The open sheet and those after it.
    public var all: [Sheet] { [sheet].compactMap { $0 } + sheets }

    /// `first`: before the other sheets that wait, such as a request, which has little time.
    public mutating func show(_ s: Sheet, first: Bool = false) {
        guard !all.contains(where: { $0.id == s.id }) else { return }
        sheets.insert(s, at: first ? 0 : sheets.count)
        next()
    }

    public mutating func say(_ n: Notice) {
        notices.append(n)
        next()
    }

    /// Closes this sheet, or takes it out of the queue.
    public mutating func close(_ id: Sheet.ID) {
        if sheet?.id == id {
            sheet = nil
            isClosing = true
        }
        sheets.removeAll { $0.id == id }
    }

    /// The owner closed the notice.
    public mutating func closeNotice() {
        guard notice != nil else { return }
        notice = nil
        isClosing = true
    }

    /// The last sheet or notice is gone from the screen (`onDismiss`).
    public mutating func closed() {
        isClosing = false
        next()
    }

    private mutating func next() {
        guard sheet == nil, notice == nil, !isClosing else { return }
        // The result of the last sheet comes before the next sheet.
        if !notices.isEmpty { notice = notices.removeFirst() }
        else if !sheets.isEmpty { sheet = sheets.removeFirst() }
    }
}
