using UnrealBuildTool;

public class ActorSync : ModuleRules
{
    public ActorSync(ReadOnlyTargetRules Target) : base(Target)
    {
        PCHUsage = PCHUsageMode.UseExplicitOrSharedPCHs;
        PublicDependencyModuleNames.AddRange(new[] { "Core", "CoreUObject", "Engine", "Json", "DeveloperSettings" });
        PrivateDependencyModuleNames.AddRange(new[] { "Sockets", "Networking" });
    }
}
