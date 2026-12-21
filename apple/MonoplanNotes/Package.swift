// swift-tools-version:5.9
//
// MonoplanNotes — how the notes' Markdown is drawn and where a caret
// may stand in it (spec/notes-plan.md §4), for the Mac's and the iOS
// app's editors. TextKit 1, which AppKit and UIKit share; the fonts and
// colours are the app's own, handed in. Over `MonoplanCore` alone: the
// Mac's package depends on this one, so its Kit cannot be used here, and
// the iOS widget does not link it. Its tests are the Mac's
// (`NotesFieldTests`), which run it in a text view.

import PackageDescription

let package = Package(
    name: "MonoplanNotes",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MonoplanNotes", targets: ["MonoplanNotes"]),
    ],
    dependencies: [
        .package(path: "../MonoplanCore"),
    ],
    targets: [
        .target(name: "MonoplanNotes", dependencies: ["MonoplanCore"], path: "Sources/MonoplanNotes"),
    ]
)
