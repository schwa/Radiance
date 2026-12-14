import Interaction3D
import simd
import SwiftUI

/// Room navigation: WASD from Interaction3D's FPV navigator, look by dragging.
struct RoomCameraController: ViewModifier {
    @Binding var cameraMatrix: simd_float4x4

    // Uses the navigator directly: fpvMovement(cameraMatrix:) in Interaction3D 0.2.2 re-renders forever.
    @State private var navigator = FPVNavigator()
    @State private var lastDragTranslation: CGSize?

    private static let dragSensitivity: Float = 0.005

    func body(content: Content) -> some View {
        content
            .fpvMovement(navigator)
            .gesture(lookGesture)
            .onAppear {
                navigator.settings = FPVMovementSettings(speed: 1.5)
                navigator.isMouseLookEnabled = false
                navigator.setPose(cameraMatrix)
            }
            .onChange(of: navigator.transform) {
                if !Self.isClose(cameraMatrix, navigator.transform) {
                    cameraMatrix = navigator.transform
                }
            }
            .onChange(of: cameraMatrix) {
                if !Self.isClose(cameraMatrix, navigator.transform) {
                    navigator.setPose(cameraMatrix)
                }
            }
    }

    private var lookGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let previous = lastDragTranslation ?? .zero
                lastDragTranslation = value.translation
                let deltaX = Float(value.translation.width - previous.width)
                let deltaY = Float(value.translation.height - previous.height)
                navigator.look(yaw: deltaX * Self.dragSensitivity, pitch: -deltaY * Self.dragSensitivity)
            }
            .onEnded { _ in
                lastDragTranslation = nil
            }
    }

    // Tolerates float error from the navigator round trip, so the two-way sync settles.
    private static func isClose(_ lhs: simd_float4x4, _ rhs: simd_float4x4) -> Bool {
        let tolerance: Float = 1e-4
        return (0..<4).allSatisfy { column in
            simd_reduce_max(abs(lhs[column] - rhs[column])) < tolerance
        }
    }
}

extension View {
    func roomCameraController(cameraMatrix: Binding<simd_float4x4>) -> some View {
        modifier(RoomCameraController(cameraMatrix: cameraMatrix))
    }
}
