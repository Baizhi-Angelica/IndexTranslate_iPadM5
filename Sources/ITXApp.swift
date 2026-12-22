//
//  ITXApp.swift
//  ITXTranslate
//
//  App 入口。默认白底，可在信息面板选择跟随系统外观。
//

import SwiftUI

@main
struct ITXTranslateApp: App {

    @AppStorage("followSystemAppearance") private var followSystemAppearance = false

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(followSystemAppearance ? nil : .light)
        }
    }
}
