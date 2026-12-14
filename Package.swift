// swift-tools-version:6.0
//
//  Package.swift
//  HJTask
//
//  Same layout as HJTask.podspec: sources and the internal header (HJTaskOperation.h) in HJTask,
//  public headers in HJTask/include/HJTask (so `#import <HJTask/HJTask.h>` works with SPM and
//  CocoaPods alike).
//
//  Tools version 6.0: the Swift tests build in the Swift 6 language mode, so strict concurrency
//  checks how the Objective-C API looks from Swift.
//
import PackageDescription

let package = Package(
    name: "HJTask",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
        .tvOS(.v15),
        .watchOS(.v8),
    ],
    products: [
        .library(name: "HJTask", targets: ["HJTask"]),
    ],
    targets: [
        .target(
            name: "HJTask",
            path: "HJTask",
            publicHeadersPath: "include",
            // the sources import the public headers by file name
            cSettings: [.headerSearchPath("include/HJTask")],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("UIKit", .when(platforms: [.iOS, .tvOS])),
            ]
        ),
        .testTarget(
            name: "HJTaskTests",
            dependencies: ["HJTask"],
            path: "Tests/HJTaskTests"
        ),
        .testTarget(
            name: "HJTaskSwiftTests",
            dependencies: ["HJTask"],
            path: "Tests/HJTaskSwiftTests"
        ),
    ]
)
