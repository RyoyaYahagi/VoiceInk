import SwiftUI

struct MiniRecorderView<S: RecorderStateProvider & ObservableObject>: View {
    @ObservedObject var stateProvider: S
    @ObservedObject var recorder: Recorder
    let onRecordButtonTapped: () -> Void

    private let controlBarHeight: CGFloat = 40
    private let compactWidth: CGFloat = 160
    private let compactCornerRadius: CGFloat = 20

    private var controlBar: some View {
        HStack(spacing: 0) {
            RecorderRecordButton(
                recordingState: stateProvider.recordingState,
                action: onRecordButtonTapped
            )
            .padding(.leading, 10)

            Spacer(minLength: 0)

            RecorderStatusDisplay(
                currentState: stateProvider.recordingState,
                audioMeterProvider: recorder.audioMeterSnapshot
            )
            .padding(.trailing, 14)
        }
        .frame(height: controlBarHeight)
    }

    var body: some View {
        controlBar
            .frame(width: compactWidth)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: compactCornerRadius, style: .continuous))
            .gesture(WindowDragGesture())
            .allowsWindowActivationEvents()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}
