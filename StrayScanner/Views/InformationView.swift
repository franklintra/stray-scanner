//
//  InformationView.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 2/28/21.
//  Copyright © 2021 Stray Robots. All rights reserved.
//

import SwiftUI

struct InformationView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    bodyText("This app records video and depth datasets with the camera and the LiDAR scanner.")

                    heading("Scan a Room")
                    bodyText("The colours over the camera picture show what you have scanned:")
                    bodyText("""
                    • Hatched: not scanned yet.
                    • Amber: partly scanned. Look at it again from closer or from another angle.
                    • Clear, with thin lines: complete.
                    """)
                    bodyText("Walk slowly and turn slowly, because fast moves blur the video. Scan the floor, the corners and behind the furniture too.")
                    bodyText("Finish where you started, and point the phone at the first thing you scanned. This helps to line up the start and the end of the scan.")

                    heading("Your Data Stays on This Phone")
                    bodyText("The app has no account and sends nothing over the network. A recording leaves the phone only when you share it or copy it.")

                    heading("Copy Recordings to a Computer")
                    bodyText("""
                    1. Open a recording and tap Share. The app makes a ZIP file that you can send with AirDrop or save to Files.

                    2. Or connect the phone with a cable. On a Mac, open Finder, choose the phone, then Files and Stray Scanner. On Windows, use iTunes. Each folder is one recording.

                    3. Or open the Files app, then On My iPhone and Stray Scanner.
                    """)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                VStack(alignment: .leading, spacing: 10) {
                    heading("Credits and Licence")
                    bodyText("Stray Scanner was made by Stray Robots. It is open source, under the MIT licence.")
                    bodyText("Copyright 2023 Stray Robots, Inc.")
                    Link("GitHub project", destination: URL(string: "https://github.com/StrayRobots/scanner")!)

                    heading("Disclaimer")
                    bodyText("This application is provided as is. In no event shall the authors or copyright holders be liable for any claim, damages or other liability arising from using, or in connection with using the software.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .bottom])
            }
            .background(Color("BackgroundColor").ignoresSafeArea())
            .navigationTitle("About This App")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .tint(Color("TextColor"))
                }
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.title3)
            .fontWeight(.bold)
            .foregroundStyle(Color("TextColor"))
            .padding(.top, 12)
            .accessibilityAddTraits(.isHeader)
    }

    private func bodyText(_ text: String) -> some View {
        Text(text)
            .font(.body)
            .foregroundStyle(Color("TextColor"))
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct InformationView_Previews: PreviewProvider {
    static var previews: some View {
        InformationView()
    }
}
