#pragma once

#include "CoreMinimal.h"
#include "ActorSync.h"
#include "GameFramework/Actor.h"
#include "EntityProbe.generated.h"

UCLASS()
class AProbeDredger : public AActor
{
    GENERATED_BODY()
public:
    AProbeDredger();
    virtual void Tick(float Seconds) override;
    UPROPERTY() TObjectPtr<UActorSyncComponent> Sync;
    UPROPERTY() FString TargetId;
    UPROPERTY() bool bRequestOpen = false;
    UPROPERTY() bool bGrappleOpen = false;
    UPROPERTY() bool bLocalLight = true;
private:
    float Elapsed = 0.f;
    FString Last;
};

UCLASS()
class AProbeWinch : public AActor
{
    GENERATED_BODY()
public:
    AProbeWinch();
    virtual void Tick(float Seconds) override;
    UPROPERTY() TObjectPtr<UActorSyncComponent> Sync;
    UPROPERTY() double SetpointM = 0.;
    UPROPERTY() double LineM = 0.;
private:
    FString Last;
};
