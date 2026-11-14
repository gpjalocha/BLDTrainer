import SwiftUI

/// Settings → About → Acknowledgements: the open-source projects the app is built on, with the
/// licence they are distributed under.
///
/// Both entries are GPL-3.0, which requires crediting the work and giving every recipient a
/// copy of the licence — so the full text ships in the bundle (`Resources/GPL-3.0.txt`,
/// verbatim from gnu.org) rather than as a link that only works online.
struct AcknowledgementsView: View {
    private struct Credit: Identifiable {
        let name: String
        let holder: String
        let usage: String
        let url: URL
        var id: String { name }
    }

    private static let credits: [Credit] = [
        Credit(name: "csTimer",
               holder: "cs0x7f and contributors",
               usage: "The Bluetooth protocols of every supported smart cube (GAN, MoYu, Giiker, GoCube, QiYi) — packet decoding, encryption and move recovery — are ported from csTimer's cube drivers.",
               url: URL(string: "https://github.com/cs0x7f/cstimer")!),
        Credit(name: "blddb",
               holder: "nbwzx and contributors",
               usage: "The bundled algorithm database — every published corner, edge, flip, twist, LTCT and parity alg used to recognize your executions and to suggest algs — is generated from blddb's data. The Speffz and Chichu lettering presets follow blddb's tables.",
               url: URL(string: "https://github.com/nbwzx/blddb")!),
    ]

    var body: some View {
        Form {
            Section {
                Text("BLD Trainer is free software, licensed under the GNU General Public License v3.0; its source code is on GitHub. It builds on the work of these open-source projects. Thank you to their authors.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            ForEach(Self.credits) { credit in
                Section(credit.name) {
                    Text(credit.usage)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    LabeledContent("Copyright", value: credit.holder)
                    LabeledContent("Licence", value: "GPL-3.0")
                    Link(destination: credit.url) {
                        Label(credit.url.host.map { $0 + credit.url.path } ?? credit.url.absoluteString,
                              systemImage: "arrow.up.right.square")
                    }
                }
            }

            Section {
                NavigationLink("GNU General Public License v3.0") {
                    LicenseTextView()
                }
            }
        }
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The bundled GPL-3.0 text, reflowed for a phone screen. The file is hard-wrapped at ~75
/// columns for terminals; shown as-is, every line would wrap a second time mid-sentence on a
/// narrow screen. Paragraphs (blank-line separated) are rejoined into single lines instead —
/// the text itself is untouched, only its line breaks.
struct LicenseTextView: View {
    private static let paragraphs: [String] = {
        guard let url = Bundle.main.url(forResource: "GPL-3.0", withExtension: "txt"),
              let raw = try? String(contentsOf: url, encoding: .utf8)
        else { return ["The licence text could not be loaded. It is available at https://www.gnu.org/licenses/gpl-3.0.html"] }
        return raw.components(separatedBy: "\n\n")
            .map { paragraph in
                paragraph.split(separator: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: " ")
            }
            .filter { !$0.isEmpty }
    }()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(Self.paragraphs.indices, id: \.self) { i in
                    Text(Self.paragraphs[i])
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .textSelection(.enabled)
            .padding()
        }
        .navigationTitle("GPL-3.0")
        .navigationBarTitleDisplayMode(.inline)
    }
}
