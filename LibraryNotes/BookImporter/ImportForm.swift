// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import LibraryNotesCore
import SwiftUI
import UniformTypeIdentifiers

/// A form that presents source-specific options for library and book imports.
@MainActor
struct ImportForm: View {
  enum Source: String, CaseIterable, Identifiable {
    case dogearedLibrary
    case goodreads
    case libraryThing

    var id: Self { self }

    var title: String {
      switch self {
      case .dogearedLibrary: "Dogeared Library"
      case .goodreads: "Goodreads CSV"
      case .libraryThing: "LibraryThing JSON"
      }
    }

    var contentTypes: [UTType] {
      switch self {
      case .dogearedLibrary: [.libnotes, .kvcrdt]
      case .goodreads: [.commaSeparatedText]
      case .libraryThing: [.json]
      }
    }

    var allowsMultipleSelection: Bool { self == .dogearedLibrary }
  }

  var importAction: @MainActor ([BookImportRequest<URL>]) -> Void
  @State private var downloadCoverImages = false
  @State private var dryRun = true
  @State private var hashtags = ""
  @State private var pickerSource: Source?
  @State private var selectedSource: Source?
  @State private var selectedURLs: [URL] = []
  @Environment(\.dismiss) var dismiss

  var body: some View {
    NavigationView {
      Form {
        Section(header: Text("Import Source"), footer: Text(selectionFooter)) {
          ForEach(Source.allCases) { source in
            Button {
              pickerSource = source
            } label: {
              HStack {
                Text(source.title)
                Spacer()
                Image(systemName: source == .dogearedLibrary ? "books.vertical" : "doc")
              }
            }
            .listRowBackground(Color(uiColor: .grailSecondaryGroupedBackground))
          }
        }
        if selectedSource != nil, selectedSource != .dogearedLibrary {
          Section(header: Text("Options"), footer: Text("If set, \(AppDelegate.appName) will download cover images from Open Library.")) {
            Toggle("Download Cover Images", isOn: $downloadCoverImages)
          }.listRowBackground(Color(uiColor: .grailSecondaryGroupedBackground))
          Section(footer: Text("Optional: Apply #hashtags for all imported books. Example: #goodreads")) {
            TextField("#hashtag", text: $hashtags)
          }.listRowBackground(Color(uiColor: .grailSecondaryGroupedBackground))
          if UIApplication.isSimulator {
            Section(header: Text("Debugging")) {
              Toggle("Dry Run", isOn: $dryRun)
            }.listRowBackground(Color(uiColor: .grailSecondaryGroupedBackground))
          }
        }
      }
      .navigationTitle("Import")
      .toolbar {
        ToolbarItem(placement: .navigationBarLeading) {
          Button("Cancel") {
            dismiss()
          }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
          Button(action: dispatchImportRequests) {
            Text("Import").bold()
          }.disabled(selectedURLs.isEmpty)
        }
      }
    }
    .navigationViewStyle(StackNavigationViewStyle())
    .sheet(item: $pickerSource) { source in
      DocumentPickerView(
        contentTypes: source.contentTypes,
        allowsMultipleSelection: source.allowsMultipleSelection
      ) { urls in
        selectedSource = source
        selectedURLs = urls
      }
    }
    .tint(Color(UIColor.grailTint))
  }

  private var selectionFooter: String {
    guard !selectedURLs.isEmpty else {
      return "Choose a Dogeared library, Goodreads CSV, or LibraryThing JSON file. Multiple Dogeared libraries can be imported in sequence."
    }
    return selectedURLs.map(\.lastPathComponent).joined(separator: ", ")
  }

  func dispatchImportRequests() {
    importAction(selectedURLs.map { selectedURL in
      BookImportRequest(
        item: selectedURL,
        hashtags: hashtags,
        downloadCoverImages: downloadCoverImages,
        dryRun: dryRun && UIApplication.isSimulator
      )
    })
  }
}

struct ImportForm_Previews: PreviewProvider {
  static var previews: some View {
    ImportForm(importAction: { _ in })
//      .previewDevice("iPod touch (7th generation)")
  }
}
