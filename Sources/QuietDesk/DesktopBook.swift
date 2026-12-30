import Foundation
import QuietDeskCore

extension WorkspacePanels {
    func bookRecord(_ book: AccountAddressBook, _ ref: AccountDeviceReference, title: String) -> RPC.BookRecord {
        let version = book.editVersion(ref)
        let key = rowID("\(book.generation):\(ref.kind.rawValue):\(ref.id):\(version.version):\(version.pending):\(version.conflict)")
        let group = ref.kind == .group
        let entry = book.value(ref)
        let value = RPC.BookValue(name: (group ? entry?.name : entry?.alias) ?? "", group: entry?.groupID ?? "",
                                  tags: entry?.tags ?? [], pinned: entry?.pinned == true)
        let options = group ? [] : book.groups.map { RPC.OptionName(id: $0.ref.id, name: $0.value.name ?? "") }
        return .init(key: key, title: title, isGroup: group, draft: version.pending, conflict: version.conflict,
                     exists: entry != nil, busy: !book.available, issue: book.issue, value: value, groups: options)
    }

    func changeBook(_ input: RPC.BookChange, book: AccountAddressBook, ref: AccountDeviceReference) throws {
        let live = bookRecord(book, ref, title: "")
        guard live.key == input.key, !live.busy else { throw RPC.Failure.stale }
        switch input.edit {
        case .save:
            guard !live.draft, let value = input.value else { throw RPC.Failure.stale }
            if value.name.unicodeScalars.count > 64 || value.name.rangeOfCharacter(from: .controlCharacters) != nil ||
                (live.isGroup && value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                throw RPC.Failure.invalid("name", t("请检查名称，最多 64 个字符。", "Check the name, up to 64 characters."))
            }
            if !live.isGroup && !value.group.isEmpty && !live.groups.contains(where: { $0.id == value.group }) {
                throw RPC.Failure.invalid("group", t("请重新选择分组。", "Select a current group."))
            }
            let tags = value.tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard tags.count <= 16, Set(tags).count == tags.count,
                  tags.allSatisfy({ $0.unicodeScalars.count <= 64 && $0.rangeOfCharacter(from: .controlCharacters) == nil })
            else { throw RPC.Failure.invalid("tags", t("最多 16 个不同标签，每个最多 64 个字符。", "Use up to 16 unique tags of up to 64 characters.")) }
        case .remove: guard live.exists && !live.draft else { throw RPC.Failure.stale }
        case .discard: guard live.draft else { throw RPC.Failure.stale }
        case .overwrite, .merge: guard live.conflict && live.draft else { throw RPC.Failure.stale }
        }
        try book.edit(ref, version: book.editVersion(ref).version, generation: book.generation,
                      name: input.value?.name ?? "", groupID: input.value?.group, tagList: input.value?.tags ?? [],
                      pinned: input.value?.pinned == true, action: input.edit.rawValue)
    }
}
