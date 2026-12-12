import SwiftUI

/// Side-by-side & interactive reveal-slider Before/After visual comparison block for Run Metric
/// & Visual Diff Ledger cards (UI Critic HIG: side-by-side on wide/unfolded Duo/Desktop with
/// optional reveal slider; segmented Before | After | Compare reveal slider on compact widths).
struct CantripImageCompareBlock: View {
    enum Mode: String, CaseIterable {
        case sideBySide = "Side-by-side"
        case compare = "Compare"
        case before = "Before"
        case after = "After"
    }

    let block: CantripCard.Block
    @ObservedObject var remote: CantripRemoteModel
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var mode: Mode?
    @State private var sliderPosition: CGFloat = 0.5
    @State private var beforeImage: UIImage?
    @State private var afterImage: UIImage?

    private var isWide: Bool {
        #if os(iOS)
        return horizontalSizeClass == .regular
        #else
        return true
        #endif
    }

    private var activeMode: Mode {
        mode ?? (isWide ? .sideBySide : .compare)
    }

    private var availableModes: [Mode] {
        isWide ? [.sideBySide, .compare] : [.before, .after, .compare]
    }

    private var beforeLabel: String { block.beforeLabel ?? "Before" }
    private var afterLabel: String { block.afterLabel ?? "After" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let title = block.title, !title.isEmpty {
                    Text(verbatim: title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                Spacer(minLength: 4)
                Picker("Comparison view", selection: Binding(
                    get: { activeMode },
                    set: { mode = $0 }
                )) {
                    ForEach(availableModes, id: \.self) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: isWide ? 220 : 240)
            }

            switch activeMode {
            case .sideBySide:
                HStack(alignment: .top, spacing: 10) {
                    labeledImage(beforeImage, label: beforeLabel)
                    labeledImage(afterImage, label: afterLabel)
                }
            case .before:
                labeledImage(beforeImage, label: beforeLabel)
            case .after:
                labeledImage(afterImage, label: afterLabel)
            case .compare:
                revealSliderView
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .task(id: "\(block.beforeImageID ?? "")|\(block.afterImageID ?? "")") {
            if let bid = block.beforeImageID, beforeImage == nil {
                beforeImage = try? await remote.linkPreviewImage(id: bid)
            }
            if let aid = block.afterImageID, afterImage == nil {
                afterImage = try? await remote.linkPreviewImage(id: aid)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(block.accessibilityLabel ?? "Visual diff comparison: \(beforeLabel) vs \(afterLabel)")
    }

    @ViewBuilder
    private func labeledImage(_ image: UIImage?, label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            if let image {
                #if os(iOS)
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                #else
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                #endif
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.06))
                    .frame(height: 140)
                    .overlay { ProgressView().controlSize(.small) }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var revealSliderView: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let splitX = width * sliderPosition
                ZStack(alignment: .leading) {
                    if let afterImage {
                        #if os(iOS)
                        Image(uiImage: afterImage).resizable().scaledToFit().frame(width: width)
                        #else
                        Image(nsImage: afterImage).resizable().scaledToFit().frame(width: width)
                        #endif
                    }
                    if let beforeImage {
                        #if os(iOS)
                        Image(uiImage: beforeImage).resizable().scaledToFit().frame(width: width)
                            .mask(Rectangle().frame(width: splitX).frame(maxWidth: .infinity, alignment: .leading))
                        #else
                        Image(nsImage: beforeImage).resizable().scaledToFit().frame(width: width)
                            .mask(Rectangle().frame(width: splitX).frame(maxWidth: .infinity, alignment: .leading))
                        #endif
                    }
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: 2)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .offset(x: splitX - 1)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            sliderPosition = min(max(val.location.x / width, 0.05), 0.95)
                        }
                )
            }
            .frame(height: 220)
            HStack {
                Text(verbatim: beforeLabel).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Slider(value: $sliderPosition, in: 0.05...0.95)
                    .frame(maxWidth: 160)
                    .accessibilityLabel("Before and after reveal position")
                Spacer()
                Text(verbatim: afterLabel).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
    }
}
