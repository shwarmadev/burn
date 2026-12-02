// The build profile's Swift values (profile/public.json keys loggerSubsystem and remoteHost).
// Plain `swift build` and `swift test` compile the public record below, so they need no
// generation step. The scripted builds run scripts/profile-swift.sh, which writes the chosen
// profile's record to the git-ignored Generated.swift, and pass -DBURN_PROFILE_GENERATED, so
// that file's record replaces this one. With the flag and no generated file, the build fails.
// BuildProfileTests keeps these equal to profile/public.json.
public enum BuildProfile {
    /// The unified log subsystem of the account service and its helper.
    public static let loggerSubsystem = field(1)
    /// The box's ssh host, as the laptop's app reaches it (Remote.box).
    public static let remoteHost = field(2)
    /// The sha256 of the profile file these values came from, as a marker
    /// (scripts/check-burn-profile.sh). A plain build has none.
    public static let profileDigest = field(0)

    /// Every value comes out of one string literal that starts with the marker, so any binary that
    /// reads a value also carries its profile's marker. The builds check the built binaries for it
    /// (scripts/build-app.sh, scripts/install-sampler.sh), so a Generated.swift that another build
    /// rewrote mid-build cannot ship unnoticed.
    private static func field(_ index: Int) -> String {
        String(record.split(separator: "\n", omittingEmptySubsequences: false)[index])
    }
}

#if !BURN_PROFILE_GENERATED
extension BuildProfile {
    /// "marker\nloggerSubsystem\nremoteHost"
    static let record = "burn-profile-swift-sha256:none\ndev.burn\nburn-box"
}
#endif
