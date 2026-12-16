import SwiftUI

struct Pending {
    enum Kind {
        case payment(amount: Int)
        case sly(propertyID: UUID)
        case dealBreaker(color: PropertyColor)
    }
    enum Stage { case respond, pay(amount: Int) }

    var kind: Kind
    var actor: Int
    var targets: [Int]          // remaining targets, first is the current one
    var responder: Int
    var negated = false
    var stage: Stage = .respond

    var currentTarget: Int? { targets.first }

    var summary: String {
        switch kind {
        case .payment(let a): return "Payment of \(a)M demanded"
        case .sly: return "Sly Deal: a property is being taken"
        case .dealBreaker(let c): return "Deal Breaker: your complete \(c.title) set is being taken"
        }
    }
}

enum Phase { case playing, discarding }

final class GameEngine: ObservableObject {
    @Published var players: [Player]
    @Published var current = 0
    @Published var deck: [Card]
    @Published var discardPile: [Card] = []
    @Published var playsLeft = 3
    @Published var phase: Phase = .playing
    @Published var pending: Pending?
    @Published var viewer = 0
    @Published var needsHandoff = true
    @Published var winner: Int?
    @Published var message = ""

    /// Number of complete property sets needed to win.
    let setsToWin: Int

    // MARK: Setup

    static func allowedTargets(playerCount: Int) -> ClosedRange<Int> {
        playerCount == 2 ? 3...8 : 3...5
    }

    init(names: [String], setsToWin: Int) {
        let count = min(max(names.count, 2), 4)
        let range = GameEngine.allowedTargets(playerCount: count)
        self.setsToWin = min(max(setsToWin, range.lowerBound), range.upperBound)
        self.players = names.prefix(count).enumerated().map { i, n in
            Player(name: n.trimmingCharacters(in: .whitespaces).isEmpty ? "Player \(i + 1)" : n)
        }
        self.deck = DeckBuilder.make()
        for i in players.indices { draw(5, for: i) }
        draw(2, for: 0)
        message = "\(players[0].name) starts."
    }

    // MARK: Helpers

    var currentPlayer: Player { players[current] }

    private func draw(_ n: Int, for index: Int) {
        for _ in 0..<n {
            if deck.isEmpty {
                deck = discardPile.shuffled()
                discardPile = []
            }
            guard !deck.isEmpty else { return }
            players[index].hand.append(deck.removeFirst())
        }
    }

    private func setViewer(_ i: Int) {
        viewer = i
        needsHandoff = true
    }

    private func removeFromHand(_ card: Card, of index: Int) -> Bool {
        guard let i = players[index].hand.firstIndex(where: { $0.id == card.id }) else { return false }
        players[index].hand.remove(at: i)
        return true
    }

    private var canPlay: Bool {
        winner == nil && pending == nil && phase == .playing && playsLeft > 0
    }

    private func spend(_ card: Card, toDiscard: Bool) -> Bool {
        guard canPlay, removeFromHand(card, of: current) else { return false }
        playsLeft -= 1
        if toDiscard { discardPile.append(card) }
        return true
    }

    private func checkWin(_ index: Int) {
        if players[index].completedCount >= setsToWin {
            winner = index
        }
    }

    // MARK: Simple plays

    func bank(_ card: Card) {
        if case .property = card.kind { return }
        if case .wild = card.kind { return }
        guard spend(card, toDiscard: false) else { return }
        players[current].bank.append(card)
        message = "\(currentPlayer.name) banked \(card.title)."
    }

    func playProperty(_ card: Card, as color: PropertyColor) {
        switch card.kind {
        case .property(let c): guard c == color else { return }
        case .wild(let options): guard options.contains(color) else { return }
        default: return
        }
        guard spend(card, toDiscard: false) else { return }
        players[current].properties.append(PlayedProperty(card: card, color: color))
        message = "\(currentPlayer.name) played \(color.title)."
        checkWin(current)
    }

    func playPassGo(_ card: Card) {
        guard case .action(.passGo) = card.kind, spend(card, toDiscard: true) else { return }
        draw(2, for: current)
        message = "\(currentPlayer.name) drew 2 cards."
    }

    // MARK: Targeted actions

    func playDebtCollector(_ card: Card, target: Int) {
        guard case .action(.debtCollector) = card.kind, target != current,
              spend(card, toDiscard: true) else { return }
        start(.payment(amount: 5), targets: [target])
    }

    func playBirthday(_ card: Card) {
        guard case .action(.birthday) = card.kind, spend(card, toDiscard: true) else { return }
        let others = (1..<players.count).map { (current + $0) % players.count }
        start(.payment(amount: 2), targets: others)
    }

    func playRent(_ card: Card, color: PropertyColor, target: Int) {
        guard case .action(.rent) = card.kind, target != current,
              players[current].count(of: color) > 0,
              spend(card, toDiscard: true) else { return }
        start(.payment(amount: players[current].rent(for: color)), targets: [target])
    }

    func playSlyDeal(_ card: Card, target: Int, property: PlayedProperty) {
        guard case .action(.slyDeal) = card.kind, target != current,
              players[target].stealableProperties.contains(where: { $0.id == property.id }),
              spend(card, toDiscard: true) else { return }
        start(.sly(propertyID: property.id), targets: [target])
    }

    func playDealBreaker(_ card: Card, target: Int, color: PropertyColor) {
        guard case .action(.dealBreaker) = card.kind, target != current,
              players[target].isComplete(color),
              spend(card, toDiscard: true) else { return }
        start(.dealBreaker(color: color), targets: [target])
    }

    // MARK: Pending resolution

    private func start(_ kind: Pending.Kind, targets: [Int]) {
        pending = Pending(kind: kind, actor: current, targets: targets, responder: targets[0])
        beginTarget()
    }

    private func beginTarget() {
        guard var p = pending else { return }
        guard let t = p.currentTarget else { finishPending(); return }
        p.responder = t
        p.negated = false
        p.stage = .respond
        pending = p
        if players[t].hand.contains(where: { $0.isJustSayNo }) {
            setViewer(t)
        } else {
            resolveTarget()
        }
    }

    /// The responder chooses whether to play Just Say No.
    func respond(playJustSayNo: Bool) {
        guard var p = pending, case .respond = p.stage else { return }
        if playJustSayNo, let card = players[p.responder].hand.first(where: { $0.isJustSayNo }) {
            _ = removeFromHand(card, of: p.responder)
            discardPile.append(card)
            p.negated.toggle()
            let target = p.targets[0]
            let who = p.responder
            let other = (who == p.actor) ? target : p.actor
            p.responder = other
            pending = p
            message = "\(players[who].name) played Just Say No!"
            if players[other].hand.contains(where: { $0.isJustSayNo }) {
                setViewer(other)
            } else {
                resolveTarget()
            }
            return
        }
        resolveTarget()
    }

    private func resolveTarget() {
        guard var p = pending, let t = p.currentTarget else { return }
        if p.negated {
            message = "\(players[t].name) blocked the action."
            popTarget()
            return
        }
        switch p.kind {
        case .payment(let amount):
            if players[t].totalAssets == 0 || amount == 0 {
                message = "\(players[t].name) has nothing to pay."
                popTarget()
            } else {
                p.stage = .pay(amount: amount)
                pending = p
                setViewer(t)
            }
        case .sly(let id):
            if let i = players[t].properties.firstIndex(where: { $0.id == id }) {
                let prop = players[t].properties.remove(at: i)
                players[p.actor].properties.append(prop)
                message = "\(players[p.actor].name) took a \(prop.color.title) from \(players[t].name)."
            }
            popTarget()
        case .dealBreaker(let color):
            let taken = players[t].properties.filter { $0.color == color }
            players[t].properties.removeAll { $0.color == color }
            players[p.actor].properties.append(contentsOf: taken)
            message = "\(players[p.actor].name) took the \(color.title) set from \(players[t].name)!"
            popTarget()
        }
    }

    /// Selected cards are bank cards and/or property cards (by id).
    func totalValue(of ids: Set<UUID>, for index: Int) -> Int {
        let b = players[index].bank.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.bankValue }
        let p = players[index].properties.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.value }
        return b + p
    }

    func canSubmitPayment(_ ids: Set<UUID>) -> Bool {
        guard let p = pending, case .pay(let amount) = p.stage, let t = p.currentTarget else { return false }
        let total = totalValue(of: ids, for: t)
        let allIDs = Set(players[t].bank.map { $0.id } + players[t].properties.map { $0.id })
        return total >= amount || ids == allIDs
    }

    func submitPayment(_ ids: Set<UUID>) {
        guard canSubmitPayment(ids), let p = pending, let t = p.currentTarget else { return }
        let bankCards = players[t].bank.filter { ids.contains($0.id) }
        let props = players[t].properties.filter { ids.contains($0.id) }
        players[t].bank.removeAll { ids.contains($0.id) }
        players[t].properties.removeAll { ids.contains($0.id) }
        players[p.actor].bank.append(contentsOf: bankCards)
        players[p.actor].properties.append(contentsOf: props)
        message = "\(players[t].name) paid \(players[p.actor].name)."
        popTarget()
    }

    private func popTarget() {
        guard var p = pending else { return }
        if !p.targets.isEmpty { p.targets.removeFirst() }
        pending = p
        checkWin(p.actor)
        if winner != nil { pending = nil; return }
        beginTarget()
    }

    private func finishPending() {
        pending = nil
        setViewer(current)
    }

    // MARK: Turn end

    func endTurn() {
        guard winner == nil, pending == nil else { return }
        if players[current].hand.count > 7 {
            phase = .discarding
            return
        }
        nextTurn()
    }

    func discard(_ card: Card) {
        guard phase == .discarding, removeFromHand(card, of: current) else { return }
        discardPile.append(card)
        if players[current].hand.count <= 7 { nextTurn() }
    }

    private func nextTurn() {
        phase = .playing
        current = (current + 1) % players.count
        playsLeft = 3
        let n = players[current].hand.isEmpty ? 5 : 2
        draw(n, for: current)
        message = "\(players[current].name)'s turn."
        setViewer(current)
    }
}
