// 闪念之间：文件列表里常驻的本机文档。
// 聊天里长按文本消息选「一闪」，挑出的词会拼成一段话追加到这里的新段落。

import Foundation
import SwiftUI
import NaturalLanguage

enum SparkDoc {
    static let displayName = "闪念之间"

    static var fileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("\(displayName).txt")
    }

    /// 早期版本存成 .md，存在的话把内容迁到 .txt。
    private static func migrateIfNeeded() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let old = docs.appendingPathComponent("\(displayName).md")
        let new = fileURL
        guard FileManager.default.fileExists(atPath: old.path),
              !FileManager.default.fileExists(atPath: new.path) else { return }
        if let data = try? Data(contentsOf: old) {
            try? data.write(to: new)
        }
        try? FileManager.default.removeItem(at: old)
    }

    /// 确保文档存在，返回可预览的文件地址。
    static func ensureFile() -> URL {
        migrateIfNeeded()
        let url = fileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "".write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }

    static func write(_ text: String) {
        let url = ensureFile()
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func read() -> String {
        (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
    }

    /// 把一段文本作为新段落追加到文档末尾，段落之间空一行。
    @discardableResult
    static func appendParagraph(_ text: String) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return false }
        let url = ensureFile()
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var next = old
        if next.isEmpty {
            next = line + "\n"
        } else {
            if !next.hasSuffix("\n") { next += "\n" }
            if !next.hasSuffix("\n\n") { next += "\n" }
            next += line + "\n"
        }
        do {
            try next.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    /// 拆词：中文按分词切开，英文按单词切开；去掉纯标点 / 空白，同一词只留一次（保持出现顺序）。
    static func words(from text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var seen = Set<String>()
        var result: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let token = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { return true }
            // 纯标点 / 符号不算词
            guard token.rangeOfCharacter(from: .alphanumerics) != nil else { return true }
            let key = token.lowercased()
            if seen.insert(key).inserted {
                result.append(token)
            }
            return true
        }
        return result
    }
}

/// 「一闪」拆词选择页：点词选中，确认后拼成一段追加到「闪念之间」。
struct FlashWordSheet: View {
    let text: String
    /// 记录完成后回调（可选），用于回到上一层时提示。
    var onSaved: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var words: [String] = []
    /// 按点击顺序记录选中的词下标。
    @State private var selectedOrder: [Int] = []
    @State private var failed = false
    @State private var toast = false

    private var selectedWords: [String] {
        selectedOrder.compactMap { $0 < words.count ? words[$0] : nil }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("点选想留下的词，确认后会拼成一段，记到「闪念之间」的新段落里。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if words.isEmpty {
                        Text("这段文本里没有可以拆出的词。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 40)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 10, alignment: .leading)], alignment: .leading, spacing: 10) {
                            ForEach(Array(words.enumerated()), id: \.offset) { idx, word in
                                let on = selectedOrder.contains(idx)
                                Button {
                                    if on {
                                        selectedOrder.removeAll { $0 == idx }
                                    } else {
                                        selectedOrder.append(idx)
                                    }
                                } label: {
                                    Text(word)
                                        .font(.system(size: 15, weight: on ? .semibold : .regular))
                                        .foregroundStyle(on ? Color.white : Color.primary)
                                        .lineLimit(1)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .frame(maxWidth: .infinity)
                                        .background(
                                            on ? Color.accentColor : Color(.secondarySystemBackground),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        if !selectedWords.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("将记下")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(selectedWords.joined(separator: " "))
                                    .font(.subheadline)
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .padding(.top, 4)
                        }
                    }
                }
                .padding(18)
            }
            .navigationTitle("闪一下")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("记下") {
                        guard SparkDoc.appendParagraph(selectedWords.joined(separator: " ")) else {
                            failed = true
                            return
                        }
                        onSaved?()
                        withAnimation(.easeOut(duration: 0.2)) { toast = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
                            dismiss()
                        }
                    }
                    .disabled(selectedWords.isEmpty || toast)
                }
            }
            .onAppear {
                if words.isEmpty { words = SparkDoc.words(from: text) }
            }
            .alert("记下失败", isPresented: $failed) {
                Button("好", role: .cancel) {}
            } message: {
                Text("没能写入「闪念之间」，请稍后再试。")
            }
            if toast {
                Text("已记下这个闪念")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.78), in: Capsule())
                    .padding(.top, 14)
                    .transition(.opacity)
            }
            }
        }
    }
}

/// 「闪念之间」查看 / 编辑页：纯文本，直接改，自动保存。
struct SparkDocEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(alignment: .center) {
                    Text("闪念之间")
                        .font(.title3.weight(.bold))
                    Spacer()
                    Button("完成") {
                        SparkDoc.write(text)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                Divider()
                TextEditor(text: $text)
                    .font(.body)
                    .padding(.horizontal, 13)
                    .padding(.top, 6)
                    .scrollContentBackground(.hidden)
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                if text.isEmpty { text = SparkDoc.read() }
            }
            .onChange(of: text) { _, new in
                SparkDoc.write(new)
            }
        }
    }
}
