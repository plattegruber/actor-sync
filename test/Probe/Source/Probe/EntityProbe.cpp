#include "EntityProbe.h"
#include "ActorSyncBinding.h"
#include "Components/BoxComponent.h"
#include "Components/SceneComponent.h"

AProbeDredger::AProbeDredger()
{
    PrimaryActorTick.bCanEverTick = true;
    auto* Hull = CreateDefaultSubobject<UBoxComponent>(TEXT("Hull"));
    SetRootComponent(Hull);
    Hull->SetMobility(EComponentMobility::Movable);
    Hull->SetCollisionProfileName(TEXT("PhysicsActor"));
    Hull->SetLinearDamping(0.f);
    Hull->SetAngularDamping(0.f);
    Hull->SetEnableGravity(false);

    Sync = CreateDefaultSubobject<UActorSyncComponent>(TEXT("Sync"));
    Sync->TypeKey = TEXT("dredger");
    Sync->Bindings = {
        ACTOR_SYNC_FIELD("target_id", TargetId, Elixir),
        ACTOR_SYNC_FIELD("grapple_requested_open", bRequestOpen, Elixir),
        ACTOR_SYNC_FIELD("grapple_open", bGrappleOpen, UnrealWhileGranted)
    };
}

void AProbeDredger::Tick(float Seconds)
{
    Super::Tick(Seconds);
    if (!Sync->PhysicsOwner) return;
    // Stand-in actuator. A jam leaves a legitimate difference between request and sensor.
    if (bGrappleOpen == bRequestOpen) Elapsed = 0.f;
    else if ((Elapsed += Seconds) >= 0.5f) bGrappleOpen = bRequestOpen;

    const FString State = FString::Printf(TEXT("%s %s %d %d %d"), *Sync->PersistentId,
        *TargetId, int32(bRequestOpen), int32(bGrappleOpen), int32(bLocalLight));
    if (State != Last)
    {
        Last = State;
        UE_LOG(LogTemp, Display, TEXT("ENTITY_SHIP %s drift=%d"), *State, Sync->ValidateBindingsNow());
    }
}

AProbeWinch::AProbeWinch()
{
    PrimaryActorTick.bCanEverTick = true;
    SetRootComponent(CreateDefaultSubobject<USceneComponent>(TEXT("Mount")));
    Sync = CreateDefaultSubobject<UActorSyncComponent>(TEXT("Sync"));
    Sync->TypeKey = TEXT("winch");
    Sync->AttachedFields = true;
    Sync->RequestPhysics = false;
    Sync->Bindings = {
        ACTOR_SYNC_FIELD("setpoint_m", SetpointM, Elixir),
        ACTOR_SYNC_FIELD("line_m", LineM, UnrealWhileGranted)
    };
}

void AProbeWinch::Tick(float Seconds)
{
    Super::Tick(Seconds);
    auto* Parent = Sync->BoundParent.Get();
    if (!Sync->HasGrant || !IsValid(Parent)) return;
    if (GetAttachParentActor() != Parent)
        AttachToActor(Parent, FAttachmentTransformRules::SnapToTargetNotIncludingScale);
    LineM = FMath::FInterpConstantTo(LineM, SetpointM, double(Seconds), 10.);
    const FString State = FString::Printf(TEXT("%s %s %.2f %.2f %d"), *Sync->PersistentId,
        *Sync->ParentId, SetpointM, LineM, int32(GetAttachParentActor() == Parent));
    if (State != Last)
    {
        Last = State;
        UE_LOG(LogTemp, Display, TEXT("ENTITY_WINCH %s drift=%d"), *State, Sync->ValidateBindingsNow());
    }
}
