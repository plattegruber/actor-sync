#include "CoreMinimal.h"
#include "ActorSync.h"
#include "FuelTank.h"
#include "EntityProbe.h"
#include "ProbeVessel.h"
#include "Engine/World.h"
#include "EngineUtils.h"
#include "Modules/ModuleManager.h"
#include "Misc/CommandLine.h"
#include "Misc/Parse.h"
#include "Components/SceneComponent.h"

// The test project independently counts actual Actors after physics. It never
// supplies a pose, a grant, or a replacement for the plugin's socket.
class FProbeModule : public FDefaultGameModuleImpl
{
    FDelegateHandle Handle;
    double Next = 0.;
    bool Reported = false;
    bool RequestedRefill = false;
    double OwnerSince = 0.;
    bool Siblings = false;
    bool Fleet = false;
    bool ProbeDrift = false;
    FString CheckedSession;
    TWeakObjectPtr<AActor> ObservedMount;
    double MountedStartX = 0.;

    void Observe(UWorld* World, ELevelTick, float)
    {
        if (!World || !World->IsGameWorld() || FPlatformTime::Seconds() < Next) return;
        Next = FPlatformTime::Seconds() + .2;
        if (Fleet)
        {
            TSet<FString> Ids;
            int32 Owners = 0;
            for (TActorIterator<AActorSyncVessel> It(World); It; ++It)
            {
                if (!It->Sync->Bound) continue;
                const FString& Id = It->Sync->PersistentId;
                if (Ids.Contains(Id)) UE_LOG(LogTemp, Error, TEXT("PROBE_DUPLICATE %s"), *Id);
                Ids.Add(Id);
                if (It->Sync->PhysicsOwner) ++Owners;
            }
            if (const auto* Service = World->GetSubsystem<UActorSyncWorld>())
                UE_LOG(LogTemp, Display, TEXT("PROBE_FLEET %d %d %d"), Ids.Num(), Owners, Service->DeferredGroups);
            return;
        }
        TSet<FString> TankIds;
        AFuelTank* First = nullptr;
        AFuelTank* Second = nullptr;
        for (TActorIterator<AFuelTank> It(World); It; ++It)
        {
            const FString& Id = It->Sync->PersistentId;
            const bool IsSecond = Siblings && Id == TEXT("tank-2");
            if (TankIds.Contains(Id) || (!IsSecond && Id != TEXT("tank-1")))
                UE_LOG(LogTemp, Error, TEXT("PROBE_DUPLICATE tank %s"), *Id);
            TankIds.Add(Id);
            if (!It->Sync->Bound) continue;
            if (It->Sync->AttachedFields)
            {
                auto* Mount = It->Sync->BoundParent.Get();
                if (!IsValid(Mount) || It->GetAttachParentActor() != Mount ||
                    It->Sync->ParentId != TEXT("ship") ||
                    It->Sync->PhysicsOwner || It->GetRootComponent()->IsSimulatingPhysics() ||
                    !Mount->GetActorTransform().InverseTransformPosition(It->GetActorLocation()).Equals(
                        FVector(0., IsSecond ? 300. : 0., 200.), .5))
                {
                    UE_LOG(LogTemp, Error, TEXT("PROBE_BAD_MOUNT"));
                    continue;
                }
                if (!It->Sync->HasGrant)
                {
                    const double MountX = Mount->GetActorLocation().X;
                    if (ObservedMount.Get() != Mount)
                    {
                        ObservedMount = Mount;
                        MountedStartX = MountX;
                    }
                    auto* ParentSync = Mount->FindComponentByClass<UActorSyncComponent>();
                    if (ParentSync && !ParentSync->RequestPhysics && MountX - MountedStartX >= 200.)
                    {
                        UE_LOG(LogTemp, Display, TEXT("PROBE_MOUNT moving_host"));
                        ParentSync->AcquirePhysics();
                    }
                }
                else UE_LOG(LogTemp, Display, TEXT("PROBE_MOUNT granted"));
            }
            if (!It->Sync->HasGrant) continue;
            if (It->fuel_liters != -1.) UE_LOG(LogTemp, Error, TEXT("PROBE_LOCAL_OVERWRITE"));
            if (ProbeDrift)
            {
                const auto* Service = World->GetSubsystem<UActorSyncWorld>();
                if (Service && CheckedSession != Service->Session)
                {
                    CheckedSession = Service->Session;
                    const double Fuel = It->FuelRemaining;
                    const bool Valve = It->IsValveOpen;
                    It->fuel_liters = 123.;
                    It->IsValveOpen = !Valve;
                    const int32 Initial = It->Sync->ValidateBindingsNow();
                    It->FuelRemaining = 75.;
                    const int32 Drift = It->Sync->ValidateBindingsNow();
                    const int32 Repeated = It->Sync->ValidateBindingsNow();
                    const bool Untouched = It->FuelRemaining == 75. && It->fuel_liters == 123. &&
                        It->IsValveOpen != Valve;
                    // Restore the test writes before the next checkpoint.
                    It->FuelRemaining = Fuel;
                    It->fuel_liters = -1.;
                    It->IsValveOpen = Valve;
                    if (!Untouched || Initial != 0 || Drift != 1 || Repeated != 1 ||
                        It->Sync->ValidateBindingsNow() != 0)
                    {
                        UE_LOG(LogTemp, Error, TEXT("PROBE_BAD_DRIFT"));
                    }
                    else
                    {
                        UE_LOG(LogTemp, Display, TEXT("PROBE_DRIFT_OK %.2f"), Fuel);
                    }
                }
            }
            // The runner requests a refill by setting 75 L after the host has
            // observed a closed valve.
            if (It->FuelRemaining == 75. && !RequestedRefill)
                RequestedRefill = !It->RequestRefill(10.).IsEmpty();
            // Opening only on request leaves the restart check dependent on
            // the host baseline for closing the valve.
            if (It->WantsValveOpen) It->IsValveOpen = true;
            if (IsSecond) Second = *It;
            else First = *It;
        }
        if (Siblings && First && Second)
        {
            if (First->Sync->BoundParent.Get() != Second->Sync->BoundParent.Get())
                UE_LOG(LogTemp, Error, TEXT("PROBE_BAD_MOUNT siblings"));
            // Require both observations on the same tick and in stable ID order.
            UE_LOG(LogTemp, Display, TEXT("PROBE_PAIR %.2f %d %.2f %d"),
                First->FuelRemaining, First->IsValveOpen ? 1 : 0,
                Second->FuelRemaining, Second->IsValveOpen ? 1 : 0);
        }
        else if (!Siblings && First)
            UE_LOG(LogTemp, Display, TEXT("PROBE_TANK %.2f %d"), First->FuelRemaining, First->IsValveOpen ? 1 : 0);
        int32 Count = 0;
        AActorSyncVessel* Ship = nullptr;
        double X = 0.;
        for (TActorIterator<AActorSyncVessel> It(World); It; ++It)
        {
            auto* Component = It->FindComponentByClass<UActorSyncComponent>();
            if (Component && Component->PersistentId == TEXT("tow")) continue;
            ++Count;
            Ship = *It;
            X = It->GetActorLocation().X / 100.;
        }
        if (Count > 1)
        {
            UE_LOG(LogTemp, Error, TEXT("PROBE_DUPLICATE"));
            return;
        }
        auto* Sync = Ship ? Ship->Sync.Get() : nullptr;
        if (!Sync || !Sync->Bound || !Sync->PhysicsOwner || Sync->PersistentId != TEXT("ship")) return;
        UE_LOG(LogTemp, Display, TEXT("PROBE_OWNER %s %.6f"), *Ship->Mission, X);
        // Allow the first 10 Hz checkpoint to reach the demo even if the
        // journey passed the destination while the editor was starting.
        if (OwnerSince == 0.) OwnerSince = FPlatformTime::Seconds();
        if (FPlatformTime::Seconds() - OwnerSince >= 1. && X >= 155. && !Reported && Ship->Mission == TEXT("outbound"))
        {
            Reported = !Ship->CargoArrived(TEXT("shipment-1")).IsEmpty();
        }
    }
public:
    virtual void StartupModule() override
    {
        ProbeDrift = FParse::Param(FCommandLine::Get(), TEXT("ProbeDrift"));
        Fleet = FParse::Param(FCommandLine::Get(), TEXT("ProbeFleet"));
        Siblings = FParse::Param(FCommandLine::Get(), TEXT("ProbeSiblings"));
        auto* Settings = GetMutableDefault<UActorSyncSettings>();
        if (FParse::Param(FCommandLine::Get(), TEXT("ProbeEntities")))
        {
            Settings->Classes.Add(TEXT("dredger"), TSoftClassPtr<AActor>(AProbeDredger::StaticClass()));
            Settings->Classes.Add(TEXT("winch"), TSoftClassPtr<AActor>(AProbeWinch::StaticClass()));
            Settings->Versions.Add(TEXT("dredger"), 1);
            Settings->Versions.Add(TEXT("winch"), 1);
            return;
        }
        Settings->Classes.Add(TEXT("vessel"), TSoftClassPtr<AActor>(AActorSyncVessel::StaticClass()));
        Settings->Versions.Add(TEXT("vessel"), 1);
        UClass* TankClass = FParse::Param(FCommandLine::Get(), TEXT("ProbeMounted"))
            ? AMountedFuelTank::StaticClass() : AFuelTank::StaticClass();
        Settings->Classes.Add(TEXT("fuel_tank"), TSoftClassPtr<AActor>(TankClass));
        Settings->Versions.Add(TEXT("fuel_tank"), 1);
        Handle = FWorldDelegates::OnWorldPostActorTick.AddRaw(this,&FProbeModule::Observe);
    }
    virtual void ShutdownModule() override
    {
        if (Handle.IsValid()) FWorldDelegates::OnWorldPostActorTick.Remove(Handle);
    }
};
IMPLEMENT_PRIMARY_GAME_MODULE(FProbeModule, Probe, "Probe");
