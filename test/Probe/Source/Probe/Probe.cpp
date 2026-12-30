#include "CoreMinimal.h"
#include "ActorSync.h"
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

    void Observe(UWorld* World, ELevelTick, float)
    {
        if (!World || !World->IsGameWorld() || FPlatformTime::Seconds() < Next) return;
        Next = FPlatformTime::Seconds() + .2;
        int32 Count = 0;
        UActorSyncComponent* Sync = nullptr;
        double X = 0.;
        for (TActorIterator<AActorSyncVessel> It(World); It; ++It)
        {
            ++Count;
            Sync = It->FindComponentByClass<UActorSyncComponent>();
            X = It->GetActorLocation().X / 100.;
        }
        if (Count > 1)
        {
            UE_LOG(LogTemp, Error, TEXT("PROBE_DUPLICATE"));
            return;
        }
        if (!Sync || !Sync->Bound || !Sync->PhysicsOwner || Sync->PersistentId != TEXT("ship")) return;
        UE_LOG(LogTemp, Display, TEXT("PROBE_OWNER %s %.6f"), *Sync->Mission, X);
        if (X >= 155. && !Reported && Sync->Mission == TEXT("outbound"))
        {
            Reported = !Sync->CargoArrived(TEXT("shipment-1")).IsEmpty();
        }
    }
public:
    virtual void StartupModule() override
    {
        Handle = FWorldDelegates::OnWorldPostActorTick.AddRaw(this,&FProbeModule::Observe);
    }
    virtual void ShutdownModule() override
    {
        FWorldDelegates::OnWorldPostActorTick.Remove(Handle);
    }
};
IMPLEMENT_PRIMARY_GAME_MODULE(FProbeModule, Probe, "Probe");
