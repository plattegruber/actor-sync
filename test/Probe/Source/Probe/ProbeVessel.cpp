#include "ProbeVessel.h"
#include "Camera/CameraComponent.h"
#include "GameFramework/PlayerController.h"
#include "Components/StaticMeshComponent.h"
#include "Engine/StaticMesh.h"
#include "UObject/ConstructorHelpers.h"
#include "Engine/World.h"
#include "Misc/CommandLine.h"
#include "Misc/Parse.h"

AActorSyncVessel::AActorSyncVessel()
{
    auto* Mesh = CreateDefaultSubobject<UStaticMeshComponent>(TEXT("Hull"));
    SetRootComponent(Mesh);
    static ConstructorHelpers::FObjectFinder<UStaticMesh> Cube(TEXT("/Engine/BasicShapes/Cube.Cube"));
    Mesh->SetStaticMesh(Cube.Object);
    Mesh->SetMobility(EComponentMobility::Movable);
    Mesh->SetCollisionProfileName(TEXT("PhysicsActor"));
    Mesh->SetEnableGravity(false);
    Mesh->SetLinearDamping(0);
    Mesh->SetAngularDamping(0);
    Sync = CreateDefaultSubobject<UActorSyncComponent>(TEXT("Sync"));
    Sync->TypeKey = TEXT("vessel");
    Sync->Bindings = {
        {TEXT("callsign"), GET_MEMBER_NAME_CHECKED(AActorSyncVessel, Callsign), EActorSyncWriter::Elixir},
        {TEXT("mission"), GET_MEMBER_NAME_CHECKED(AActorSyncVessel, Mission), EActorSyncWriter::Elixir}
    };
    Sync->Commands = {TEXT("begin_capture")};
    Sync->Events = {TEXT("cargo_arrived"), TEXT("cable_snapped")};
    auto* Camera=CreateDefaultSubobject<UCameraComponent>(TEXT("DemoCamera"));
    Camera->SetupAttachment(Mesh);
    Camera->SetRelativeLocation(FVector(-400.,250.,200.));
    Camera->SetRelativeRotation(FVector(400.,-250.,-200.).Rotation());
}

void AActorSyncVessel::PostInitializeComponents()
{
    Super::PostInitializeComponents();
    // In the mounted probe, exercise host pose streaming before acquisition.
    if (FParse::Param(FCommandLine::Get(), TEXT("ProbeMounted"))) Sync->RequestPhysics = false;
    Sync->OnState.AddUniqueDynamic(this, &AActorSyncVessel::SyncState);
    Sync->OnCommand.AddUniqueDynamic(this, &AActorSyncVessel::HandleCommand);
}

void AActorSyncVessel::SyncState(FString Detail)
{
    if (Detail == TEXT("released")) Following = false;
    if (!Following && Detail == TEXT("bound") && Sync->PersistentId == TEXT("ship"))
    {
        if (auto* Player = GetWorld()->GetFirstPlayerController())
        {
            Player->SetViewTarget(this);
            Following = true;
        }
    }
}

void AActorSyncVessel::HandleCommand(FString RequestId, FString Name, const FActorSyncArguments& Arguments)
{
    const auto* Target = Arguments.Strings.Find(TEXT("target_id"));
    if (Name != TEXT("begin_capture") || !Target || Target->IsEmpty())
    {
        Sync->Complete(RequestId, TEXT("rejected"));
        return;
    }
    CaptureTarget = *Target;
    Sync->Complete(RequestId, TEXT("target_set"));
}

FString AActorSyncVessel::CargoArrived(const FString& ShipmentId)
{
    if (ShipmentId.IsEmpty() || FTCHARToUTF8(*ShipmentId).Length() > 128) return {};
    FActorSyncArguments Args;
    Args.Strings.Add(TEXT("shipment_id"), ShipmentId);
    return Sync->ReportEvent(TEXT("cargo_arrived"), Args);
}

FString AActorSyncVessel::CableSnapped(const FString& CableId)
{
    if (CableId.IsEmpty() || FTCHARToUTF8(*CableId).Length() > 128) return {};
    FActorSyncArguments Args;
    Args.Strings.Add(TEXT("cable_id"), CableId);
    return Sync->ReportEvent(TEXT("cable_snapped"), Args);
}
