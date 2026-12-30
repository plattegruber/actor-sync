#include "FuelTank.h"
#include "Components/BoxComponent.h"

AFuelTank::AFuelTank()
{
    auto* Hull = CreateDefaultSubobject<UBoxComponent>(TEXT("Hull"));
    SetRootComponent(Hull);
    Hull->SetMobility(EComponentMobility::Movable);
    Hull->SetCollisionProfileName(TEXT("PhysicsActor"));
    Hull->SetEnableGravity(false);
    Sync = CreateDefaultSubobject<UActorSyncComponent>(TEXT("Sync"));
    Sync->TypeKey = TEXT("fuel_tank");
    Sync->RequestPhysics = true;
    Sync->Events = {TEXT("request_refill")};
    Sync->Bindings = {
        {TEXT("fuel_liters"), GET_MEMBER_NAME_CHECKED(AFuelTank, FuelRemaining), EActorSyncWriter::Elixir},
        {TEXT("valve_requested_open"), GET_MEMBER_NAME_CHECKED(AFuelTank, WantsValveOpen), EActorSyncWriter::Elixir},
        {TEXT("valve_actual_open"), GET_MEMBER_NAME_CHECKED(AFuelTank, IsValveOpen), EActorSyncWriter::UnrealWhileGranted}
    };
}

FString AFuelTank::RequestRefill(double Liters)
{
    FActorSyncArguments Args;
    Args.Numbers.Add(TEXT("liters"), Liters);
    return Sync->ReportEvent(TEXT("request_refill"), Args);
}

AMountedFuelTank::AMountedFuelTank()
{
    Sync->AttachedFields = true;
    Sync->RequestPhysics = false;
    SetActorEnableCollision(false);
}

void AMountedFuelTank::PostInitializeComponents()
{
    Super::PostInitializeComponents();
    Sync->OnState.AddUniqueDynamic(this, &AMountedFuelTank::HandleBinding);
}

void AMountedFuelTank::HandleBinding(FString Detail)
{
    if (Detail == TEXT("released"))
    {
        DetachFromActor(FDetachmentTransformRules::KeepWorldTransform);
        return;
    }
    AActor* Mount = Sync->BoundParent.Get();
    if (Detail == TEXT("bound") && IsValid(Mount) && GetAttachParentActor() != Mount)
    {
        AttachToActor(Mount, FAttachmentTransformRules::SnapToTargetNotIncludingScale);
        const double Side = Sync->PersistentId == TEXT("tank-2") ? 300. : 0.;
        SetActorRelativeLocation(FVector(0., Side, 200.));
    }
}
