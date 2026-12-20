import AppKit
import SwiftUI

struct CleanupReview: Decodable {
    let suggestions:[CleanupSuggestion]
    let bytes:Int64
    let incomplete:Bool
    var moveableBytes:Int64 { suggestions.filter { $0.can_move != false }.reduce(0) { $0 + $1.bytes } }
}

struct CleanupSuggestion: Decodable, Identifiable {
    let id:String, title:String, reason:String, icon:String, relative:String
    let bytes:Int64, count:Int
    let files:[CleanupFile]
    let can_move:Bool?
}

struct CleanupFile:Decodable,Identifiable {
    let id:String, name:String, bytes:Int64
}
struct CleanupPick:Encodable {
    let category:String, name:String, id:String
}
struct CleanupRemoval:Encodable { let picks:[CleanupPick] }
struct CleanupResult:Decodable { let moved:Int, skipped:Int }

struct CleanupView: View {
    @Environment(\.dashboardPageInset) private var pageInset
    @ObservedObject var model: Dashboard
    var body: some View {
        ScrollView(.vertical,showsIndicators:false) {
            VStack(alignment:.leading,spacing:18) {
                HStack(alignment:.center) {
                    VStack(alignment:.leading,spacing:6) {
                        Text("Cleanup").font(.system(size:36,weight:.semibold))
                        Text("Review caches, logs, build files, and other disk usage.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { Task { await model.reviewCleanup() } } label: {
                        Label("Refresh",systemImage:"arrow.clockwise").padding(.horizontal,12).padding(.vertical,7)
                    }.buttonStyle(.borderless).floatingControls().disabled(model.cleanupBusy)
                }
                HStack(spacing:16) {
                    DashGlyph(symbol:"sparkles",tint:.teal,dimension:52)
                    VStack(alignment:.leading,spacing:4) {
                        Text(model.cleanupReview.map { size($0.moveableBytes) } ?? "—")
                            .font(.system(size:31,weight:.semibold,design:.rounded)).monospacedDigit()
                        Text("Eligible for review · Nothing is selected automatically").foregroundStyle(.secondary)
                        if let review = model.cleanupReview, review.bytes > review.moveableBytes {
                            Text(size(review.bytes - review.moveableBytes) + " shown separately for Finder review")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if model.cleanupBusy { ProgressView().controlSize(.small) }
                }.padding(18).dashboardCard()
                if let outcome = model.cleanupOutcome {
                    Label(outcome,systemImage:"info.circle").foregroundStyle(.secondary)
                }
                if !model.cleanupSelections.isEmpty {
                    HStack {
                        Text("\(model.cleanupSelections.count) selected").font(.callout)
                        Spacer()
                        Button("Move Selected to Trash…",role:.destructive) { model.confirmCleanup = true }
                            .disabled(model.cleanupBusy)
                    }.padding(14).dashboardCard(15)
                }
                if let error = model.cleanupError { Label(error,systemImage:"exclamationmark.triangle").foregroundStyle(.orange) }
                if let review = model.cleanupReview {
                    if review.incomplete {
                        Label("Some locations couldn’t be read. The estimate may be incomplete.",systemImage:"info.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if review.suggestions.isEmpty {
                        Text("Nothing found in the locations checked.").foregroundStyle(.secondary)
                            .padding(18).frame(maxWidth:.infinity,alignment:.leading).dashboardCard()
                    }
                    ForEach(review.suggestions) { item in
                        DisclosureGroup {
                            VStack(alignment:.leading,spacing:9) {
                                if item.count > item.files.count {
                                    Text("Showing the \(item.files.count) largest items.").font(.caption).foregroundStyle(.secondary)
                                }
                                if item.files.count > 8 {
                                    ScrollView { cleanupRows(item) }
                                        .dashboardListScrollIndicators().frame(height:250)
                                        .dashboardListCard(12)
                                } else {
                                    cleanupRows(item)
                                }
                            }.padding(.top,10)
                        } label: {
                        HStack(spacing:12) {
                            DashGlyph(symbol:item.icon,tint:.blue,dimension:36)
                            VStack(alignment:.leading,spacing:4) {
                                Text(item.title).font(.headline)
                                Text(item.reason).font(.callout).foregroundStyle(.secondary)
                                Text("\(item.count) items · "+size(item.bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Spacer(minLength:12)
                            Button("Show Folder") {
                                NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(item.relative))
                            }.buttonStyle(.borderless)
                        }
                        }.padding(14).dashboardCard(15)
                    }
                }
            }.padding(28)
        }.contentMargins(.top,pageInset,for:.scrollContent)
            .scrollIndicators(.never,axes:.vertical)
            .task { if model.cleanupReview == nil { await model.reviewCleanup() } }
            .confirmationDialog("Move \(model.cleanupSelections.count) items to Trash?",isPresented:$model.confirmCleanup,titleVisibility:.visible) {
                Button("Move to Trash",role:.destructive) { Task { await model.removeCleanupSelection() } }
                Button("Cancel",role:.cancel) {}
            } message: { Text("Only the selected items will be moved. You can recover them from Trash.") }
    }

    private func cleanupRows(_ item:CleanupSuggestion) -> some View {
        LazyVStack(alignment:.leading,spacing:0) {
            ForEach(item.files) { file in
                let key = item.id+"/"+file.id
                Group {
                    if item.can_move == false {
                        cleanupFileLabel(file)
                    } else {
                        Toggle(isOn:Binding(
                            get:{ model.cleanupSelections.contains(key) },
                            set:{ if $0 { model.cleanupSelections.insert(key) } else { model.cleanupSelections.remove(key) } }
                        )) { cleanupFileLabel(file) }
                            .toggleStyle(.checkbox)
                    }
                }.padding(.vertical,5).padding(.horizontal,10)
                if file.id != item.files.last?.id { Divider().opacity(0.5).padding(.horizontal,10) }
            }
        }
    }

    private func cleanupFileLabel(_ file:CleanupFile) -> some View {
        HStack {
            Text(file.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(size(file.bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

}
