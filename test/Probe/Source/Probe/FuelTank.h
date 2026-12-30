#pragma once

#include "CoreMinimal.h"
#include "ActorSync.h"
#include "GameFramework/Actor.h"
#include "FuelTank.generated.h"

UCLASS()
class AFuelTank : public AActor
{
    GENERATED_BODY()
public:
    AFuelTank();
    UFUNCTION(BlueprintCallable, Category="Tank") FString RequestRefill(double Liters);
    UPROPERTY(VisibleAnywhere, BlueprintReadOnly, Category="Tank") TObjectPtr<UActorSyncComponent> Sync;
    UPROPERTY(BlueprintReadOnly, Category="Tank") double FuelRemaining = 0.;
    UPROPERTY(BlueprintReadOnly, Category="Tank") bool WantsValveOpen = false;
    UPROPERTY(BlueprintReadWrite, Category="Tank") bool IsValveOpen = true;
    // Deliberately unbound, despite having the same name as a wire field.
    UPROPERTY(BlueprintReadWrite, Category="Tank") double fuel_liters = -1.;
};

// Example game policy for a replaceable child with no independent body.
UCLASS()
class AMountedFuelTank : public AFuelTank
{
    GENERATED_BODY()
public:
    AMountedFuelTank();
    virtual void PostInitializeComponents() override;

private:
    UFUNCTION() void HandleBinding(FString Detail);
};
