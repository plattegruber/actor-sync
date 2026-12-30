#include "CoreMinimal.h"
#include "ActorSync.h"
#include "FuelTank.h"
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
            // The test actuator opens on request. A false request alone does
            // not reset it, so the restart check depends on the host baseline.
            if (It->WantsValveOpen) It->IsValveOpen = true;
            UE_LOG(LogTemp, Display, TEXT("PROBE_TANK %.2f %d"), It->FuelRemaining, It->IsValveOpen ? 1 : 0);
        }
        int32 Count = 0;
        UActorSyncComponent* Sync = nullptr;
        double X = 0.;
        for (TActorIterator<AActorSyncVessel> It(World); It; ++It)
        {
            auto* Component = It->FindComponentByClass<UActorSyncComponent>();
            if (Component && Component->PersistentId == TEXT("tow")) continue;
            ++Count;
            Sync = Component;
            X = It->GetActorLocation().X / 100.;
        }
        if (Count > 1)
        {
            UE_LOG(LogTemp, Error, TEXT("PROBE_DUPLICATE"));
            return;
        }
        if (!Sync || !Sync->Bound || !Sync->PhysicsOwner || Sync->PersistentId != TEXT("ship")) return;
        UE_LOG(LogTemp, Display, TEXT("PROBE_OWNER %s %.6f"), *Sync->Mission, X);
        // Allow the first 10 Hz checkpoint to reach the demo even if the
        // journey passed the destination while the editor was starting.
        if (OwnerSince == 0.) OwnerSince = FPlatformTime::Seconds();
        if (FPlatformTime::Seconds() - OwnerSince >= 1. && X >= 155. && !Reported && Sync->Mission == TEXT("outbound"))
        {
            Reported = !Sync->CargoArrived(TEXT("shipment-1")).IsEmpty();
        }
    }
public:
    virtual void StartupModule() override
    {
        auto* Settings = GetMutableDefault<UActorSyncSettings>();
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
