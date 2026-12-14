import MetalSprocketsGaussianSplats

extension SplatSortMetric {
    var displayName: String {
        switch self {
        case .viewDepth:
            "Distance to Plane"

        case .radialDistance:
            "Distance to Camera"
        }
    }
}
