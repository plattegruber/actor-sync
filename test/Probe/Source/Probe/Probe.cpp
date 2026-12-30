#include "CoreMinimal.h"
#include "ActorSync.h"
#include "FuelTank.h"
#include "ProbeVessel.h"
#include "Engine/World.h"
#include "EngineUtils.h"
#include "Modules/ModuleManager.h"

// The test project independently counts actual Actors after physics. It never
// supplies a pose, a grant, or a replacement for the plugin's socket.
class FProbeModule : public FDefaultGameModuleImpl
{
    FDelegateHandle Handle;
    double Next = 0.;
    bool Reported = false;
    bool RequestedRefill = false;
    double OwnerSince = 0.;

    void Observe(UWorld* World, ELevelTick, float)
    {
        if (!World || !World->IsGameWorld() || FPlatformTime::Seconds() < Next) return;
        Next = FPlatformTime::Seconds() + .2;
        int32 TankCount = 0;
        for (TActorIterator<AFuelTank> It(World); It; ++It)
        {
            if (++TankCount > 1) UE_LOG(LogTemp, Error, TEXT("PROBE_DUPLICATE tank"));
            if (!It->Sync->Bound || !It->Sync->PhysicsOwner) continue;
            if (It->fuel_liters != -1.) UE_LOG(LogTemp, Error, TEXT("PROBE_LOCAL_OVERWRITE"));
            // The runner requests a refill by setting 75 L after the host has
            // observed a closed valve. The Actor never assigns FuelRemaining.
            if (It->FuelRemaining == 75. && !RequestedRefill)
                RequestedRefill = !It->RequestRefill(10.).IsEmpty();
            // Opening only on request leaves the restart check dependent on
            // the host baseline for closing the valve.
            if (It->WantsValveOpen) It->IsValveOpen = true;
            UE_LOG(LogTemp, Display, TEXT("PROBE_TANK %.2f %d"), It->FuelRemaining, It->IsValveOpen ? 1 : 0);
        }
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
        auto* Settings = GetMutableDefault<UActorSyncSettings>();
        Settings->Classes.Add(TEXT("vessel"), TSoftClassPtr<AActor>(AActorSyncVessel::StaticClass()));
        Settings->Versions.Add(TEXT("vessel"), 1);
        Settings->Classes.Add(TEXT("fuel_tank"), TSoftClassPtr<AActor>(AFuelTank::StaticClass()));
        Settings->Versions.Add(TEXT("fuel_tank"), 1);
        Handle = FWorldDelegates::OnWorldPostActorTick.AddRaw(this,&FProbeModule::Observe);
    }
    virtual void ShutdownModule() override
    {
        FWorldDelegates::OnWorldPostActorTick.Remove(Handle);
    }
};
IMPLEMENT_PRIMARY_GAME_MODULE(FProbeModule, Probe, "Probe");
