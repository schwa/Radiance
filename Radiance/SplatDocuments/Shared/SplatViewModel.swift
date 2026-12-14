#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation
import GeometryLite3D
import Metal
import MetalSprocketsGaussianSplats
import MetalSprocketsGaussianSplatsDebug
import MetalSprocketsGaussianSplatShaders
import Observation
import os
import RadianceSupport
import Sharp
import simd
import Splats
import SwiftUI
import UniformTypeIdentifiers

nonisolated private let logger = Logger(subsystem: "com.schwa.Radiance", category: "SplatViewModel")

// MARK: - Loading State

enum SplatLoadingState: Equatable {
    case idle
    case loading
    case converting(status: String)
    case ready
    case error(String)
}

// MARK: - Loaded Cloud

/// A loaded splat cloud with its GPU data and metadata
struct LoadedSplatCloud: Identifiable {
    let id: UUID
    var displayName: String
    var cloud: GPUSplatCloud<SparkSplat>?
    let descriptor: SplatCloudDescriptor
    var bounds: BoundingBox?

    /// Whether this cloud is fully loaded and ready to render
    var isLoaded: Bool { cloud != nil }
}

// MARK: - Splat View Model

@Observable
@MainActor
final class SplatViewModel {
    // MARK: - Mode

    enum Mode {
        case single
        case multi
    }

    let mode: Mode

    // MARK: - FPS Tracking

    /// Current FPS (updated every second)
    var currentFPS: Double = 0

    /// Frame count for FPS calculation
    private var frameCount: Int = 0
    private var lastFPSUpdate: CFAbsoluteTime = 0

    /// Call this from RenderView closure to track frames
    nonisolated func recordFrame() {
        let now = CFAbsoluteTimeGetCurrent()
        Task { @MainActor in
            frameCount += 1
            if now - lastFPSUpdate >= 1.0 {
                currentFPS = Double(frameCount) / (now - lastFPSUpdate)
                frameCount = 0
                lastFPSUpdate = now
            }
        }
    }

    init(mode: Mode = .single) {
        self.mode = mode
    }

    // MARK: - Loaded Clouds

    /// All loaded splat clouds
    var loadedClouds: [LoadedSplatCloud] = []

    /// Loading state
    var loadingState: SplatLoadingState = .idle

    // MARK: - Scene Transform (single mode: model rotation)

    /// For single mode: rotation around X axis (default π to flip Y-up to Y-down)
    var modelRotationX: Float = .pi {
        didSet {
            updateSceneTransform()
            updateCameraForZoomToFit()
        }
    }
    var modelRotationY: Float = 0 {
        didSet {
            updateSceneTransform()
            updateCameraForZoomToFit()
        }
    }
    var modelRotationZ: Float = 0 {
        didSet {
            updateSceneTransform()
            updateCameraForZoomToFit()
        }
    }
    var centerModel: Bool = false {
        didSet {
            updateSceneTransform()
            updateCameraForZoomToFit()
        }
    }

    /// Computed scene transform matrix
    private(set) var sceneTransform = simd_float4x4(xRotation: .radians(.pi))
    var analysisModelTransform = simd_float4x4.identity
    var analysisCameraTransform = simd_float4x4.identity

    var renderSceneTransform: simd_float4x4 { analysisModelTransform * sceneTransform }
    var renderCameraMatrix: simd_float4x4 { analysisCameraTransform * cameraMatrix }

    func resetAnalysisTransforms() {
        analysisModelTransform = .identity
        analysisCameraTransform = .identity
    }

    private func updateSceneTransform() {
        let rotX = simd_float4x4(clockwiseXRotation: .radians(modelRotationX))
        let rotY = simd_float4x4(clockwiseYRotation: .radians(modelRotationY))
        let rotZ = simd_float4x4(clockwiseZRotation: .radians(modelRotationZ))
        let rotation = rotZ * rotY * rotX
        if centerModel, let firstBounds = loadedClouds.first?.bounds {
            let translation = simd_float4x4(translation: -firstBounds.center)
            sceneTransform = rotation * translation
        } else {
            sceneTransform = rotation
        }
    }

    // MARK: - Camera

    var cameraMode: CameraMode = .object {
        didSet {
            if !zoomToFit {
                cameraMatrix = .init(translation: cameraMode.initialPosition)
            }
        }
    }
    // Camera orientation source of truth for object (turntable) mode: one
    // rotation, shared by the turntable controller and the rotation cube.
    // cameraMatrix is derived from these in object mode. Room/spatial modes
    // keep an arbitrary matrix (roll would be lost by orbit decomposition), so
    // they use `storedCameraMatrix` directly.
    var cameraRotation = simd_quatf(angle: 0, axis: [0, 1, 0])
    var cameraDistance: Float = 5
    var cameraTarget = SIMD3<Float>.zero
    private var storedCameraMatrix = simd_float4x4(translation: [0, 0, 5])

    var cameraMatrix: simd_float4x4 {
        get {
            cameraMode == .object
                ? Self.composeCameraMatrix(rotation: cameraRotation, distance: cameraDistance, target: cameraTarget)
                : storedCameraMatrix
        }
        set {
            if cameraMode == .object {
                (cameraRotation, cameraDistance, cameraTarget) = Self.decomposeCameraMatrix(newValue, target: cameraTarget)
            } else {
                storedCameraMatrix = newValue
            }
        }
    }
    var verticalAngleOfView: Double = 90 {
        didSet { updateCameraForZoomToFit() }
    }
    var nearClip: Double = 0.01
    var farClip: Double = 1_000
    var zoomToFit: Bool = false {
        didSet {
            if zoomToFit {
                updateCameraForZoomToFit()
            } else {
                cameraMatrix = .init(translation: cameraMode.initialPosition)
            }
        }
    }
    var viewSize: CGSize = .zero {
        didSet {
            guard viewSize != oldValue else {
                return
            }
            updateCameraForZoomToFit()
        }
    }

    // MARK: - Camera Matrix Conversion

    /// Orbit camera matrix from rotation/distance/target (matches
    /// Interaction3D's CameraMatrixSynchronizer convention).
    static func composeCameraMatrix(rotation: simd_quatf, distance: Float, target: SIMD3<Float>) -> simd_float4x4 {
        let forward = rotation.act(SIMD3<Float>(0, 0, -1))
        let position = target - forward * distance
        var matrix = simd_float4x4(rotation)
        matrix.columns.3 = SIMD4<Float>(position, 1)
        return matrix
    }

    static func decomposeCameraMatrix(_ matrix: simd_float4x4, target: SIMD3<Float>, minimumDistance: Float = 0.01) -> (rotation: simd_quatf, distance: Float, target: SIMD3<Float>) {
        let position = SIMD3<Float>(matrix.columns.3.x, matrix.columns.3.y, matrix.columns.3.z)
        let offset = target - position
        let rawDistance = length(offset)
        let rotation: simd_quatf
        if rawDistance > .ulpOfOne {
            rotation = lookRotation(forward: offset / rawDistance)
        } else {
            rotation = matrixRotation(matrix)
        }
        return (rotation, max(rawDistance, minimumDistance), target)
    }

    private static func lookRotation(forward: SIMD3<Float>) -> simd_quatf {
        let worldUp = SIMD3<Float>(0, 1, 0)
        let referenceUp = abs(dot(forward, worldUp)) > 0.999 ? SIMD3<Float>(0, 0, 1) : worldUp
        let right = normalize(cross(forward, referenceUp))
        let up = cross(right, forward)
        return simd_normalize(simd_quatf(simd_float3x3(columns: (right, up, -forward))))
    }

    private static func matrixRotation(_ matrix: simd_float4x4) -> simd_quatf {
        let rotationMatrix = simd_float3x3(columns: (
            normalize(SIMD3<Float>(matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z)),
            normalize(SIMD3<Float>(matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z)),
            normalize(SIMD3<Float>(matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z))
        ))
        return simd_normalize(simd_quatf(rotationMatrix))
    }

    // MARK: - Render Settings

    var renderer: SplatRenderer = .sparkGPU
    var sortMetric: SplatSortMetric = .viewDepth
    var backgroundColor: Color = .black
    var useSphericalHarmonics: Bool = true
    var showBoundingBoxes: Bool = false
    var showReferenceGrid: Bool = false
    var showAxisLines: Bool = false
    var gridColor: Color = .white

    // MARK: - Debug Rendering

    var debugModeEnabled: Bool = false
    var debugMode: SplatDebugMode = .distanceFromCenter

    // MARK: - Culling

    var cullBoundingBoxEnabled: Bool = false
    /// Normalized culling bounds (0...1 relative to combined bounds)
    var cullMinNormalized: SIMD3<Float> = SIMD3(0, 0, 0)
    var cullMaxNormalized: SIMD3<Float> = SIMD3(1, 1, 1)

    /// Computed culling bounding box in model space
    var cullBoundingBox: MetalSprocketsGaussianSplatShaders.BoundingBox3D? {
        guard cullBoundingBoxEnabled, boundsSize != .zero else {
            return nil
        }
        let actualMin = boundsCenter - boundsSize / 2
        let minBounds = actualMin + cullMinNormalized * boundsSize
        let maxBounds = actualMin + cullMaxNormalized * boundsSize
        return MetalSprocketsGaussianSplatShaders.BoundingBox3D(minBounds: minBounds, maxBounds: maxBounds)
    }

    // MARK: - Bounds

    /// Bounds center (single cloud's center, or combined center for multi)
    private(set) var boundsCenter: SIMD3<Float> = .zero
    /// Bounds size (single cloud's size, or combined size for multi)
    private(set) var boundsSize: SIMD3<Float> = .zero

    /// Incremented when bounds are computed (triggers UI updates)
    var boundsUpdateCount: Int = 0

    // MARK: - Image Conversion State (for single-file mode)

    var sourceImage: PlatformImage?
    var isImageConversion: Bool = false
    var convertedURL: URL?
    private var sharp: Sharp?

    // MARK: - Resource Access (for multi-file mode)

    private var resourceAccess = ScopedResourceAccess()
    private var loadedCloudIDs: Set<UUID> = []

    // MARK: - Computed Properties

    /// First cloud's descriptor (for single mode info display)
    var descriptor: SplatCloudDescriptor? {
        loadedClouds.first?.descriptor
    }

    /// First cloud's GPU cloud (for single mode rendering)
    var splatCloud: GPUSplatCloud<SparkSplat>? {
        loadedClouds.first?.cloud
    }

    /// Whether all loaded clouds have spherical harmonics data
    var hasSphericalHarmonicsData: Bool {
        guard !loadedClouds.isEmpty else {
            return false
        }
        return loadedClouds.allSatisfy(\.descriptor.hasSphericalHarmonics)
    }

    /// Get enabled clouds for rendering (multi mode checks scene, single mode always returns all)
    func enabledClouds(from scene: SplatScene?) -> [GPUSplatCloud<SparkSplat>] {
        if let scene {
            let enabledIDs = Set(scene.clouds.filter(\.enabled).map(\.id))
            return loadedClouds
                .filter { enabledIDs.contains($0.id) && $0.cloud != nil }
                .compactMap(\.cloud)
        }
        return loadedClouds.compactMap(\.cloud)
    }

    /// Background color as float array for renderer
    var backgroundColorArray: [Float] {
        let resolved = backgroundColor.resolve(in: EnvironmentValues())
        return [Float(resolved.red), Float(resolved.green), Float(resolved.blue), Float(resolved.opacity)]
    }

    /// Whether SH should actually be used (enabled and available)
    var effectiveUseSphericalHarmonics: Bool {
        useSphericalHarmonics && hasSphericalHarmonicsData
    }

    // MARK: - Loading (Single File)

    /// Load a single splat file (for single-document mode)
    func load(url: URL?, contentType: UTType?) async {
        guard let url else {
            reset()
            return
        }

        // Check if this is an image that needs conversion
        if let contentType, contentType.conforms(to: .image) {
            isImageConversion = true
            cameraMode = .spatialScene
            verticalAngleOfView = 45
            modelRotationZ = .pi
            #if os(macOS)
            sourceImage = NSImage(contentsOf: url)
            #else
            sourceImage = UIImage(contentsOfFile: url.path)
            #endif
            await convertImage(url: url)
        } else {
            isImageConversion = false
            sourceImage = nil
            loadingState = .loading

            do {
                let descriptor = try SplatCloudDescriptor(url: url)

                let computedBounds = try? await descriptor.computeBounds()
                guard !Task.isCancelled else {
                    return
                }
                let center = computedBounds?.center ?? .zero
                let size = computedBounds?.size ?? .zero

                let gpuCloud = try descriptor.loadGPUSplatCloud()
                guard !Task.isCancelled else {
                    return
                }
                #if os(visionOS)
                ImmersiveState.shared.splatCloud = gpuCloud
                #endif
                let loadedCloud = LoadedSplatCloud(
                    id: UUID(),
                    displayName: url.deletingPathExtension().lastPathComponent,
                    cloud: gpuCloud,
                    descriptor: descriptor,
                    bounds: BoundingBox(min: center - size / 2, max: center + size / 2)
                )
                boundsCenter = center
                boundsSize = size
                loadedClouds = [loadedCloud]
                updateSceneTransform()
                loadingState = .ready
                applySavedCamera(for: url)
            } catch {
                if !Task.isCancelled {
                    loadingState = .error("Failed to load splat file: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Extended attribute that remembers a splat file's camera and model rotation between sessions (#35, #53).
    static let cameraAttributeName = "com.schwa.radiance.camera"

    /// The viewing state saved per document, in the .splatcamera format.
    var persistedCamera: SplatScene.CameraState {
        SplatScene.CameraState(
            matrix: cameraMatrix,
            verticalAngleOfView: verticalAngleOfView,
            mode: cameraMode.rawValue,
            nearClip: nearClip,
            farClip: farClip,
            modelRotation: SIMD3(modelRotationX, modelRotationY, modelRotationZ)
        )
    }

    /// Restores the camera on open. A .splatcamera sidecar next to the file (#59) wins over the saved attribute.
    private func applySavedCamera(for url: URL) {
        let sidecarURL = url.deletingPathExtension().appendingPathExtension("splatcamera")
        let data = (try? Data(contentsOf: sidecarURL)) ?? (try? ExtendedAttributes.data(named: Self.cameraAttributeName, at: url))
        guard let data, let camera = try? JSONDecoder().decode(SplatScene.CameraState.self, from: data) else {
            return
        }
        apply(camera: camera)
    }

    /// Writes `persistedCamera` to the file's extended attribute. Fails quietly on read-only files.
    func saveCameraAttribute(to url: URL) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try ExtendedAttributes.setData(try encoder.encode(persistedCamera), named: Self.cameraAttributeName, at: url)
        } catch {
            logger.debug("Could not save camera attribute for \(url.lastPathComponent): \(error)")
        }
    }

    private func apply(camera: SplatScene.CameraState) {
        if let mode = CameraMode(rawValue: camera.mode.capitalized) {
            cameraMode = mode
        }
        if let nearClip = camera.nearClip {
            self.nearClip = nearClip
        }
        if let farClip = camera.farClip {
            self.farClip = farClip
        }
        if let modelRotation = camera.modelRotation {
            modelRotationX = modelRotation.x
            modelRotationY = modelRotation.y
            modelRotationZ = modelRotation.z
        }
        verticalAngleOfView = camera.verticalAngleOfView
        // Last: the cameraMode didSet resets the matrix.
        cameraMatrix = camera.matrix
    }

    // MARK: - Loading (Multi-Cloud Scene)

    /// Check if we need to reload (structural change) vs just update properties
    func needsReload(for scene: SplatScene) -> Bool {
        let sceneCloudIDs = Set(scene.clouds.map(\.id))
        return sceneCloudIDs != loadedCloudIDs
    }

    /// Load clouds from a scene document (for multi-cloud mode)
    func loadClouds(from scene: SplatScene) {
        // Only reload if structural change (add/remove clouds)
        guard needsReload(for: scene) else {
            return
        }

        let targetCloudIDs = Set(scene.clouds.map(\.id))
        loadedCloudIDs = targetCloudIDs

        if scene.clouds.isEmpty {
            loadingState = .idle
            loadedClouds = []
            return
        }

        loadingState = .loading
        resourceAccess.stopAccessing()

        let resolved = resourceAccess.startAccessing(scene: scene)
        var loaded: [LoadedSplatCloud] = []

        for resolvedCloud in resolved {
            do {
                let descriptor = try SplatCloudDescriptor(url: resolvedCloud.url)
                let gpuCloud: GPUSplatCloud<SparkSplat> = try descriptor.loadGPUSplatCloud(
                    modelTransform: resolvedCloud.transform.matrix
                )

                loaded.append(LoadedSplatCloud(
                    id: resolvedCloud.id,
                    displayName: resolvedCloud.displayName ?? resolvedCloud.url.lastPathComponent,
                    cloud: gpuCloud,
                    descriptor: descriptor,
                    bounds: nil
                ))
            } catch {
                // Skip clouds that fail to load
            }
        }

        loadedClouds = loaded

        if let camera = scene.camera {
            cameraMatrix = camera.matrix
            verticalAngleOfView = camera.verticalAngleOfView
            if let mode = CameraMode(rawValue: camera.mode.capitalized) {
                cameraMode = mode
            }
        }

        loadingState = loaded.isEmpty ? .idle : .ready

        // Compute bounds in background
        Task {
            await computeBoundsForLoadedClouds()
        }
    }

    // MARK: - Image Conversion

    private func convertImage(url: URL) async {
        loadingState = .converting(status: "Initializing Sharp model...")

        do {
            if sharp == nil {
                if SharpModelManager.isModelDownloaded {
                    loadingState = .converting(status: "Loading cached model...")
                    sharp = try Sharp(modelURL: SharpModelManager.modelURL)
                } else {
                    loadingState = .error("Sharp model not found. Please download the model first.")
                    return
                }
            }

            guard let sharp else {
                loadingState = .error("Failed to initialize Sharp")
                return
            }

            let outputDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("SharpOutput")
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

            let outputName = url.deletingPathExtension().lastPathComponent + ".ply"
            let outputURL = outputDir.appendingPathComponent(outputName)

            loadingState = .converting(status: "Converting to 3D Gaussian Splats...")

            try await Task.detached {
                try sharp.convert(from: url, to: outputURL)
            }.value

            loadingState = .converting(status: "Loading converted splat cloud...")

            convertedURL = outputURL
            await load(url: outputURL, contentType: .ply)
        } catch {
            loadingState = .error("Conversion failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Bounds Computation

    /// Compute bounds for all loaded clouds that don't have them yet
    func computeBoundsForLoadedClouds() async {
        var didComputeAny = false
        for i in loadedClouds.indices where loadedClouds[i].bounds == nil {
            do {
                let bounds = try await loadedClouds[i].descriptor.computeBounds()
                loadedClouds[i].bounds = bounds
                didComputeAny = true
            } catch {
                // Skip bounds computation for clouds that fail
            }
        }
        if didComputeAny {
            boundsUpdateCount += 1
        }
    }

    /// Update combined bounds from all enabled clouds (for multi mode)
    func updateCombinedBounds(for scene: SplatScene) {
        var minBounds = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxBounds = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var hasBounds = false

        for cloud in scene.clouds where cloud.enabled {
            guard let loadedCloud = loadedClouds.first(where: { $0.id == cloud.id }), let bounds = loadedCloud.bounds else {
                continue
            }

            let transform = scene.sceneTransform.matrix * cloud.transform.matrix
            let corners: [SIMD3<Float>] = [
                SIMD3(bounds.min.x, bounds.min.y, bounds.min.z),
                SIMD3(bounds.max.x, bounds.min.y, bounds.min.z),
                SIMD3(bounds.min.x, bounds.max.y, bounds.min.z),
                SIMD3(bounds.max.x, bounds.max.y, bounds.min.z),
                SIMD3(bounds.min.x, bounds.min.y, bounds.max.z),
                SIMD3(bounds.max.x, bounds.min.y, bounds.max.z),
                SIMD3(bounds.min.x, bounds.max.y, bounds.max.z),
                SIMD3(bounds.max.x, bounds.max.y, bounds.max.z)
            ]

            for corner in corners {
                let transformed = (transform * SIMD4<Float>(corner, 1)).xyz
                minBounds = min(minBounds, transformed)
                maxBounds = max(maxBounds, transformed)
            }
            hasBounds = true
        }

        if hasBounds {
            boundsCenter = (minBounds + maxBounds) / 2
            boundsSize = maxBounds - minBounds
        } else {
            boundsCenter = .zero
            boundsSize = .zero
        }

        if zoomToFit {
            updateCameraForZoomToFit()
        }
    }

    // MARK: - Camera

    private func updateCameraForZoomToFit() {
        guard zoomToFit, cameraMode == .object else {
            return
        }
        guard viewSize.width > 0, viewSize.height > 0 else {
            return
        }
        guard boundsSize != .zero else {
            return
        }

        if mode == .single {
            updateCameraForZoomToFitSingle()
        } else {
            updateCameraForZoomToFitMulti()
        }
    }

    private func updateCameraForZoomToFitSingle() {
        // Get the maximum extent of the bounding box (after rotation)
        let rotX = simd_float4x4(clockwiseXRotation: .radians(modelRotationX))
        let rotY = simd_float4x4(clockwiseYRotation: .radians(modelRotationY))
        let rotZ = simd_float4x4(clockwiseZRotation: .radians(modelRotationZ))
        let rotation = rotZ * rotY * rotX

        // Transform the 8 corners of the bounding box and find the extents
        let center = centerModel ? SIMD3<Float>.zero : boundsCenter
        let halfSize = boundsSize / 2
        let corners: [SIMD3<Float>] = [
            center + [-halfSize.x, -halfSize.y, -halfSize.z],
            center + [halfSize.x, -halfSize.y, -halfSize.z],
            center + [-halfSize.x, halfSize.y, -halfSize.z],
            center + [halfSize.x, halfSize.y, -halfSize.z],
            center + [-halfSize.x, -halfSize.y, halfSize.z],
            center + [halfSize.x, -halfSize.y, halfSize.z],
            center + [-halfSize.x, halfSize.y, halfSize.z],
            center + [halfSize.x, halfSize.y, halfSize.z]
        ]

        var maxX: Float = 0
        var maxY: Float = 0
        var maxZ: Float = 0
        for corner in corners {
            let transformed = (rotation * SIMD4<Float>(corner, 1)).xyz
            maxX = max(maxX, abs(transformed.x))
            maxY = max(maxY, abs(transformed.y))
            maxZ = max(maxZ, abs(transformed.z))
        }

        let modelWidth = maxX * 2
        let modelHeight = maxY * 2
        let modelDepth = maxZ * 2

        let screenAspect = Float(viewSize.width / viewSize.height)
        let fovRadians = Float(verticalAngleOfView) * .pi / 180
        let halfFovTan = tan(fovRadians / 2)

        let distanceForHeight = (modelHeight / 2) / halfFovTan
        let distanceForWidth = (modelWidth / 2) / (halfFovTan * screenAspect)
        let distance = (max(distanceForHeight, distanceForWidth) + modelDepth / 2) / 0.9

        let modelCenter = centerModel ? SIMD3<Float>.zero : (rotation * SIMD4<Float>(boundsCenter, 1)).xyz
        cameraMatrix = .init(translation: [modelCenter.x, modelCenter.y, modelCenter.z + distance])
    }

    private func updateCameraForZoomToFitMulti() {
        let screenAspect = Float(viewSize.width / viewSize.height)
        let fovRadians = Float(verticalAngleOfView) * .pi / 180
        let halfFovTan = tan(fovRadians / 2)

        let modelWidth = boundsSize.x
        let modelHeight = boundsSize.y
        let modelDepth = boundsSize.z

        let distanceForHeight = (modelHeight / 2) / halfFovTan
        let distanceForWidth = (modelWidth / 2) / (halfFovTan * screenAspect)
        let distance = (max(distanceForHeight, distanceForWidth) + modelDepth / 2) / 0.9

        cameraMatrix = .init(translation: [boundsCenter.x, boundsCenter.y, boundsCenter.z + distance])
    }

    // MARK: - Reset

    func reset() {
        loadedClouds = []
        loadingState = .idle
        convertedURL = nil
        sourceImage = nil
        isImageConversion = false
        boundsCenter = .zero
        boundsSize = .zero
        resourceAccess.stopAccessing()
        loadedCloudIDs = []
        resetAnalysisTransforms()
    }

    deinit {
        MainActor.assumeIsolated {
            resourceAccess.stopAccessing()
        }
    }
}
#endif
