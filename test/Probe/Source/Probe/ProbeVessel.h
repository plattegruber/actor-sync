#pragma once

#include "CoreMinimal.h"
#include "ActorSync.h"
#include "GameFramework/Actor.h"
#include "ProbeVessel.generated.h"

UCLASS()
class AActorSyncVessel : public AActor
{
    GENERATED_BODY()
public:
    AActorSyncVessel();
    virtual void PostInitializeComponents() override;
    UPROPERTY(VisibleAnywhere, BlueprintReadOnly, Category="Vessel") TObjectPtr<UActorSyncComponent> Sync;
    UPROPERTY(BlueprintReadOnly, Category="Vessel") FString Callsign;
    UPROPERTY(BlueprintReadOnly, Category="Vessel") FString Mission;
    UPROPERTY(BlueprintReadOnly, Category="Vessel") FString CaptureTarget;
    UFUNCTION(BlueprintCallable, Category="Vessel") FString CargoArrived(const FString& ShipmentId);
    UFUNCTION(BlueprintCallable, Category="Vessel") FString CableSnapped(const FString& CableId);

private:
    UFUNCTION() void SyncState(FString Detail);
    UFUNCTION() void HandleCommand(FString RequestId, FString Name, const FActorSyncArguments& Arguments);
    bool Following = false;
};
