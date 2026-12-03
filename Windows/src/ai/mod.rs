pub mod convex;
pub mod engine;

pub use convex::{AuthEnvironmentConfig, ConvexClient, ConvexUserProfile, OAuthProvider};
pub use engine::{
    AIBYOKProvider, AICapabilities, AIEngineConfig, AIEngineResolution, AIEngineService,
    AIProcessingMode, AITaskKind, AITestResult, DetectedCLI, LocalAIProviderPreset,
};
