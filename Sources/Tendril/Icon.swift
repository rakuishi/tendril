import SwiftUI

/// アプリで使うアイコン。形は scripts/icons.swift で描き、カスタム SF Symbol として Icons.xcassets に入れる
enum Icon: String, CaseIterable {
    case folder
    case folderFill = "folder.fill"
    case worktree
    case worktreeFill = "worktree.fill"
    case changes
    case branch
    case commit
    case cloud
    case stash
    case tag
    case fetch
    case push
    case pull
    case warning
    case done
    case info
    case progress
    case person
    case chevronRight = "chevron.right"
    case chevronDown = "chevron.down"
    case checkmark
    case cross
    case running
    case globe
    case terminal

    var assetName: String { "tendril." + rawValue }
}

extension Image {
    init(icon: Icon) { self.init(icon.assetName) }
}

extension NSImage {
    convenience init?(icon: Icon) { self.init(named: icon.assetName) }
}
