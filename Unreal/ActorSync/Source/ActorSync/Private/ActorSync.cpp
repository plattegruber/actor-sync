#include "ActorSync.h"
#include "ActorSyncFields.h"
#include "Link.h"
#include "ActorSyncSpace.h"
#include "Camera/CameraComponent.h"
#include "GameFramework/PlayerController.h"
#include "Components/StaticMeshComponent.h"
#include "Engine/StaticMesh.h"
#include "Engine/World.h"
#include "Engine/Engine.h"
#include "Misc/SecureHash.h"
#include "HAL/FileManager.h"
#include "Kismet/GameplayStatics.h"
#include "Misc/FileHelper.h"
#include "UObject/ConstructorHelpers.h"

IMPLEMENT_MODULE(FDefaultModuleImpl, ActorSync)

namespace
{
    using namespace ActorWire;
    double TimeNow() { return FPlatformTime::Seconds(); }
    UActorSyncWorld* Service(const UActorSyncComponent* C)
    {
        return C->GetWorld() ? C->GetWorld()->GetSubsystem<UActorSyncWorld>() : nullptr;
    }
    UPrimitiveComponent* Root(UActorSyncComponent* C)
    {
        return IsValid(C) && IsValid(C->GetOwner()) ? Cast<UPrimitiveComponent>(C->GetOwner()->GetRootComponent()) : nullptr;
    }
    void PhysicsOff(UActorSyncComponent* C)
    {
        if (auto* Body = Root(C)) Body->SetSimulatePhysics(false);
        if (IsValid(C)) C->PhysicsOwner = false;
    }
    TArray<TSharedPtr<FJsonValue>> Numbers(std::initializer_list<double> List)
    {
        TArray<TSharedPtr<FJsonValue>> Values;
        for (double V : List) Values.Add(MakeShared<FJsonValueNumber>(V));
        return Values;
    }
    bool VectorField(const Object& M, const FString& Key, FVector& V)
    {
        const TArray<TSharedPtr<FJsonValue>>* A;
        if (!M->TryGetArrayField(Key,A) || A->Num()!=3) return false;
        for (int32 I=0; I<3; ++I)
            if (!(*A)[I]->TryGetNumber(V[I]) || !FMath::IsFinite(V[I]) || FMath::Abs(V[I])>=1.e15) return false;
        return true;
    }
    bool Apply(UActorSyncComponent* C, const Object& M, bool Simulate)
    {
        auto* Body = Root(C);
        if (!Body || !M || M->GetStringField(TEXT("frame"))!=TEXT("world") || M->GetNumberField(TEXT("origin"))!=0) return false;
        FVector P(ForceInit), V(ForceInit), W(ForceInit);
        const TArray<TSharedPtr<FJsonValue>>* Q = nullptr;
        if (!VectorField(M,TEXT("p"),P) || !VectorField(M,TEXT("v"),V) || !VectorField(M,TEXT("w"),W)
            || !M->TryGetArrayField(TEXT("q"),Q) || !Q || Q->Num()!=4) return false;
        FQuat Rotation((*Q)[0]->AsNumber(),(*Q)[1]->AsNumber(),(*Q)[2]->AsNumber(),(*Q)[3]->AsNumber());
        if (Rotation.ContainsNaN() || !Rotation.IsNormalized()) return false;
        PhysicsOff(C);
        Body->SetWorldLocationAndRotation(ActorSyncSpace::Local(P,FVector(C->GetWorld()->OriginLocation)), Rotation, false, nullptr, ETeleportType::TeleportPhysics);
        if (Simulate)
        {
            Body->SetSimulatePhysics(true);
            if (!Body->IsSimulatingPhysics()) return false;
            Body->SetPhysicsLinearVelocity(ActorSyncSpace::Velocity(V,FVector::ZeroVector));
            Body->SetPhysicsAngularVelocityInRadians(W);
            if (M->GetBoolField(TEXT("sleeping"))) Body->PutRigidBodyToSleep();
            C->PhysicsOwner = true;
        }
        return true;
    }
    Object Capture(UPrimitiveComponent* Body,double At)
    {
        auto M = MakeShared<FJsonObject>();
        const FVector P = ActorSyncSpace::World(Body->GetComponentLocation(),FVector(Body->GetWorld()->OriginLocation));
        const FVector V = Body->GetPhysicsLinearVelocity()/100.;
        const FVector W = Body->GetPhysicsAngularVelocityInRadians();
        const FQuat Q = Body->GetComponentQuat();
        M->SetArrayField(TEXT("p"),Numbers({P.X,P.Y,P.Z}));
        M->SetArrayField(TEXT("v"),Numbers({V.X,V.Y,V.Z}));
        M->SetArrayField(TEXT("w"),Numbers({W.X,W.Y,W.Z}));
        M->SetArrayField(TEXT("q"),Numbers({Q.X,Q.Y,Q.Z,Q.W}));
        M->SetStringField(TEXT("frame"),TEXT("world"));
        M->SetNumberField(TEXT("origin"),0);
        M->SetNumberField(TEXT("at"),At);
        M->SetBoolField(TEXT("sleeping"),!Body->RigidBodyIsAwake());
        return M;
    }
}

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
    CreateDefaultSubobject<UActorSyncComponent>(TEXT("Sync"));
    auto* Camera=CreateDefaultSubobject<UCameraComponent>(TEXT("DemoCamera"));
    Camera->SetupAttachment(Mesh);
    Camera->SetRelativeLocation(FVector(-400.,250.,200.));
    Camera->SetRelativeRotation(FVector(400.,-250.,-200.).Rotation());
}

void UActorSyncComponent::OnRegister()
{
    Super::OnRegister();
    if (HasBegunPlay()) if (auto* S=Service(this)) S->Register(this);
}
void UActorSyncComponent::BeginPlay()
{
    Super::BeginPlay();
    if (auto* S=Service(this)) S->Register(this);
}
void UActorSyncComponent::EndPlay(const EEndPlayReason::Type Reason)
{
    if (auto* S=Service(this)) S->Unregister(this);
    Super::EndPlay(Reason);
}
void UActorSyncComponent::OnUnregister()
{
    if (auto* S=Service(this)) S->Unregister(this);
    Super::OnUnregister();
}
FString UActorSyncComponent::CableSnapped(const FString& CableId)
{
    if (auto* S=Service(this)) return S->Report(this,TEXT("cable_snapped"),TEXT("cable_id"),CableId);
    return {};
}
FString UActorSyncComponent::CargoArrived(const FString& ShipmentId)
{
    if (auto* S=Service(this)) return S->Report(this,TEXT("cargo_arrived"),TEXT("shipment_id"),ShipmentId);
    return {};
}
void UActorSyncComponent::Complete(const FString& Id,const FString& Result)
{
    if (auto* S=Service(this)) S->Complete(Id,Result);
}
void UActorSyncComponent::AcquirePhysics()
{
    RequestPhysics=true;
    if (auto* S=Service(this)) S->Resume(S->GroupFor(PersistentId));
}
void UActorSyncComponent::ReleasePhysics()
{
    RequestPhysics=false;
    if (auto* S=Service(this)) S->Release(S->GroupFor(PersistentId));
}

bool UActorSyncWorld::DoesSupportWorldType(EWorldType::Type T) const
{
    return T==EWorldType::Game || T==EWorldType::PIE;
}
TStatId UActorSyncWorld::GetStatId() const
{
    RETURN_QUICK_DECLARE_CYCLE_STAT(UActorSyncWorld, STATGROUP_Tickables);
}
void UActorSyncWorld::OnWorldBeginPlay(UWorld& World)
{
    Super::OnWorldBeginPlay(World);
    const auto* Settings=GetDefault<UActorSyncSettings>();
    if (!Settings->Enabled) return;
    Started=true;
    Folder=FPaths::ProjectSavedDir()/TEXT("ActorSync")/FMD5::HashAnsiString(*Settings->WorldId);
    IFileManager::Get().MakeDirectory(*Folder,true);
    TArray<FString> Files;
    IFileManager::Get().FindFiles(Files,*(Folder/TEXT("*.json")),true,false);
    for (const FString& File:Files)
    {
        FString Text;
        if (FFileHelper::LoadFileToString(Text,*(Folder/File)))
        {
            auto Data=ActorWire::Parse(Text);
            if (Data && Data->GetStringField(TEXT("id"))==FPaths::GetBaseFilename(File))
            {
                Outbox.Add(FPaths::GetBaseFilename(File),Data);
                continue;
            }
        }
        Reject(TEXT("Unreadable pending report ")+File);
    }
}
void UActorSyncWorld::Deinitialize()
{
    Started=false;
    Disconnect();
    Placed.Empty();
    Super::Deinitialize();
}
void UActorSyncWorld::Notify(const FString& State)
{
    Status=State;
    OnStatus.Broadcast(Status);
}
void UActorSyncWorld::Reject(const FString& Reason)
{
    LastError=Reason;
    UE_LOG(LogTemp,Warning,TEXT("ActorSync: %s"),*Reason);
    OnStatus.Broadcast(Reason);
}
void UActorSyncWorld::Disconnect()
{
    if (Link) Link->Stop=true;
    Link.Reset();
    Session.Empty();
    Contracts.Reset();
    Cursor = FActorSyncCursor{};
    Targets.Empty();
    Members.Empty();
    Leases.Empty();
    Entities.Empty();
    Staged.Empty();
    Requested.Empty();
    Paused.Empty();
    Unavailable.Empty();
    Staging=false;
    TArray<FString> Ids;
    Bindings.GetKeys(Ids);
    for (const auto& Id:Ids) Drop(Id);
    NextTry=TimeNow()+Backoff*FMath::FRandRange(.75f,1.25f);
    Backoff=FMath::Min(15.,Backoff*2);
    Notify(TEXT("disconnected"));
}
FString UActorSyncWorld::GroupFor(const FString& Id) const
{
    const auto E=Entities.FindRef(Id);
    return E ? E->GetStringField(TEXT("group")) : FString();
}
void UActorSyncWorld::Register(UActorSyncComponent* C)
{
    if (!GetDefault<UActorSyncSettings>()->Enabled || C->PersistentId.IsEmpty()) return;
    const auto& Id=C->PersistentId;
    auto* Other=Bindings.FindRef(Id).Get();
    if (!Other) Other=Placed.FindRef(Id).Get();
    if (Other && Other!=C)
    {
        PhysicsOff(C);
        Reject(Id+TEXT(" duplicate ")+C->GetPathName()+TEXT(" and ")+Other->GetPathName());
        return;
    }
    if (!C->Bound) PhysicsOff(C);
    Placed.Add(Id,C);
    if (Started && !Staging && !Reconciling && Entities.Contains(Id)) Reconcile();
}
void UActorSyncWorld::Unregister(UActorSyncComponent* C)
{
    FString Id=C->PersistentId;
    if (Placed.FindRef(Id).Get()==C) Placed.Remove(Id);
    if (Bindings.FindRef(Id).Get()!=C) return;
    if (Leases.Contains(GroupFor(Id))) Checkpoint(GroupFor(Id),true);
    Spawned.Remove(C->GetOwner());
    Drop(Id);
}
void UActorSyncWorld::Drop(const FString& Id)
{
    Targets.Remove(Id);
    Weak Old;
    if (!Bindings.RemoveAndCopyValue(Id,Old)) return;
    BindingCount=Bindings.Num();
    if (auto* C=Old.Get())
    {
        PhysicsOff(C);
        C->Bound=false;
        auto* Actor=C->GetOwner();
        const bool Owned=Spawned.Remove(Actor)>0;
        if (!Owned && IsValid(Actor)) Actor->SetActorHiddenInGame(true);
        C->OnState.Broadcast(TEXT("released"));
        if (Owned && IsValid(Actor)) Actor->Destroy();
    }
}
void UActorSyncWorld::IndexGroups()
{
    auto Previous=MoveTemp(Members);
    Members.Empty();
    for (const auto& E:Entities) Members.FindOrAdd(GroupFor(E.Key)).Add(E.Key);

    // Retry only when the visible member IDs change. Reconciliation also
    // runs on unrelated updates and component registration at the same rev.
    for (auto It=Unavailable.CreateIterator(); It; ++It)
    {
        const auto* Before=Previous.Find(*It);
        const auto* After=Members.Find(*It);
        if (!Before || !After || Before->Num()!=After->Num() || !After->Includes(*Before))
            It.RemoveCurrent();
    }
}
void UActorSyncWorld::Reconcile()
{
    TGuardValue<bool> Guard(Reconciling,true);
    IndexGroups();
    const auto* Settings=GetDefault<UActorSyncSettings>();
    TArray<FString> Ids;
    Bindings.GetKeys(Ids);
    for (const auto& Id:Ids) if (!Entities.Contains(Id)) Drop(Id);
    for (const auto& Pair:Entities)
    {
        const FString Id=Pair.Key;
        const Json E=Pair.Value;
        const FString Type=E->GetStringField(TEXT("type"));
        auto* C=Bindings.FindRef(Id).Get();
        if (!C) C=Placed.FindRef(Id).Get();
        if (!C && E->GetStringField(TEXT("binding"))==TEXT("spawn_if_missing"))
        {
            UClass* Class=nullptr;
            if (auto* Ref=Settings->Classes.Find(Type)) Class=Ref->LoadSynchronous();
            else if (Settings->LocalDemo && Type==TEXT("vessel")) Class=AActorSyncVessel::StaticClass();
            if (Class)
            {
                auto* Actor=GetWorld()->SpawnActor<AActor>(Class,FTransform::Identity);
                C=Actor ? Actor->FindComponentByClass<UActorSyncComponent>() : nullptr;
                if (C && C->PersistentId.IsEmpty() && C->TypeKey==Type)
                {
                    C->PersistentId=Id;
                    Spawned.Add(Actor);
                }
                else { if (Actor) Actor->Destroy(); C=nullptr; }
            }
        }
        if (!C || C->TypeKey!=Type || !Root(C))
        {
            Reject(TEXT("binding pending ")+Id);
            continue;
        }
        if (C->Bound && C->Revision==E->GetNumberField(TEXT("rev")) && !Staging) continue;
        FString Error;
        if (!ActorSyncFields::Install(*C,Contracts,ActorSyncFields::Child(E,TEXT("fields")),false,Error))
        {
            Reject(Error);
            if (C->Bound) Failed=true;
            else if (Spawned.Remove(C->GetOwner())) C->GetOwner()->Destroy();
            continue;
        }
        Targets.Remove(Id);
        if (!C->PhysicsOwner && !Apply(C,E->GetObjectField(TEXT("motion")),false))
        {
            Failed=true;
            Reject(TEXT("invalid baseline ")+Id);
            continue;
        }
        Bindings.Add(Id,C);
        C->GetOwner()->SetActorHiddenInGame(false);
        if (!C->Bound && Settings->LocalDemo && Id==TEXT("ship") && C->GetOwner()->IsA<AActorSyncVessel>())
            if (auto* Player=GetWorld()->GetFirstPlayerController()) Player->SetViewTarget(C->GetOwner());
        C->Bound=true;
        C->Revision=static_cast<int64>(E->GetNumberField(TEXT("rev")));
        const auto Fields=E->GetObjectField(TEXT("fields"));
        Fields->TryGetStringField(TEXT("callsign"),C->Callsign);
        Fields->TryGetStringField(TEXT("mission"),C->Mission);
        C->OnState.Broadcast(TEXT("bound"));
    }
    BindingCount=Bindings.Num();
    if (!Staging && Status==TEXT("ready")) TryAcquire();
}
void UActorSyncWorld::TryAcquire()
{
    if (!Cursor.Ready() || Staging || Failed) return;
    TSet<FString> Groups, Missing;
    for (const auto& Pair:Entities)
    {
        FString Group=GroupFor(Pair.Key);
        Groups.Add(Group);
        bool Grounded=false;
        Pair.Value->TryGetBoolField(TEXT("grounded"),Grounded);
        auto* C=Bindings.FindRef(Pair.Key).Get();
        if (!C || !C->RequestPhysics || Grounded) Missing.Add(Group);
    }
    for (const auto& Group:Groups)
    {
        if (Missing.Contains(Group) || Requested.Contains(Group) || Leases.Contains(Group) || Paused.Contains(Group) || Unavailable.Contains(Group)) continue;
        auto M=ActorWire::Message(TEXT("acquire"));
        M->SetStringField(TEXT("group"),Group);
        M->SetNumberField(TEXT("rev"),Cursor.Revision());
        Requested.Add(Group,M->GetStringField(TEXT("id")));
        Send(M);
    }
}

double UActorSyncWorld::ServerTime() const
{
    return FMath::FloorToDouble(TimeNow()*1000.+Offset);
}

void UActorSyncWorld::Send(const Json& Data, bool Motion)
{
    if (!Link) return;
    auto M=MakeShared<FJsonObject>();
    M->Values=Data->Values;
    M->SetNumberField(TEXT("v"),1);
    M->SetStringField(TEXT("world"),GetDefault<UActorSyncSettings>()->WorldId);
    M->SetStringField(TEXT("session"),Session);
    Link->Queue(M,Motion);
}

void UActorSyncWorld::Checkpoint(const FString& Group, bool Final)
{
    auto* Lease=Leases.Find(Group);
    if (!Lease || Lease->Final) return;
    auto M=ActorWire::Message(Final ? TEXT("release") : TEXT("sample"));
    auto Bodies=MakeShared<FJsonObject>();
    auto Properties=MakeShared<FJsonObject>();
    const double At=FMath::Max(ServerTime(),Lease->LastAt);
    Lease->LastAt=At;
    const auto* GroupIds=Members.Find(Group);
    if (!GroupIds) { Failed=true; return; }
    for (const FString& EntityId:*GroupIds)
    {
        auto* C=Bindings.FindRef(EntityId).Get();
        auto* Body=Root(C);
        if (!Body || !C->PhysicsOwner) { Failed=true; return; }
        if (!ActorSyncFields::Capture(*C,*Properties))
        {
            Reject(TEXT("invalid properties for ")+EntityId);
            Failed=true;
            return;
        }
        Bodies->SetObjectField(EntityId,Capture(Body,At));
        if (Final) PhysicsOff(C);
    }
    if (Properties->Values.Num()) M->SetObjectField(TEXT("properties"),Properties);
    M->SetObjectField(TEXT("bodies"),Bodies);
    M->SetStringField(TEXT("group"),Group);
    M->SetStringField(TEXT("token"),Lease->Token);
    M->SetNumberField(TEXT("seq"),++Lease->Sequence);
    M->SetNumberField(TEXT("at"),At);
    if (Final)
    {
        Lease->Final=M;
        Lease->Retry=TimeNow()+.5;
    }
    Send(M,!Final);
}

void UActorSyncWorld::Resume(const FString& Group)
{
    Paused.Remove(Group);
    Unavailable.Remove(Group);
    if (!Staging && Status==TEXT("ready")) TryAcquire();
}
void UActorSyncWorld::Release(const FString& Group)
{
    Paused.Add(Group);
    Checkpoint(Group,true);
}

FString UActorSyncWorld::Report(UActorSyncComponent* C,const FString& Event,const FString& Field,const FString& Value)
{
    if (!C->Bound || Value.IsEmpty() || FTCHARToUTF8(*Value).Length()>128 || Outbox.Num()>=128)
    {
        Reject(TEXT("report not recorded"));
        return {};
    }
    auto M=ActorWire::Message(TEXT("event"));
    const FString Id=M->GetStringField(TEXT("id"));
    M->SetStringField(TEXT("name"),Event);
    M->SetStringField(TEXT("entity_id"),C->PersistentId);
    M->SetNumberField(TEXT("at"),ServerTime());
    if (auto* L=Leases.Find(GroupFor(C->PersistentId))) M->SetStringField(TEXT("token"),L->Token);
    auto Args=MakeShared<FJsonObject>();
    Args->SetStringField(Field,Value);
    M->SetObjectField(TEXT("args"),Args);
    const FString Path=Folder/(Id+TEXT(".json"));
    if (!FFileHelper::SaveStringToFile(ActorWire::Encode(M),*(Path+TEXT(".tmp")),FFileHelper::EEncodingOptions::ForceUTF8WithoutBOM)
        || !IFileManager::Get().Move(*Path,*(Path+TEXT(".tmp"))))
    {
        Reject(TEXT("outbox write failed"));
        return {};
    }
    Outbox.Add(Id,M);
    Send(M);
    return Id;
}

void UActorSyncWorld::RequestCreation(const FString& RequestId,const FString& TypeKey)
{
    if (Status!=TEXT("ready")) { Reject(TEXT("offline")); return; }
    auto M=ActorWire::Message(TEXT("create"));
    M->SetStringField(TEXT("id"),RequestId);
    M->SetStringField(TEXT("type"),TypeKey);
    M->SetObjectField(TEXT("args"),MakeShared<FJsonObject>());
    Send(M);
}
void UActorSyncWorld::Complete(const FString& Request,const FString& Result)
{
    auto M=ActorWire::Message(TEXT("result"));
    M->SetStringField(TEXT("ref"),Request);
    M->SetStringField(TEXT("result"),Result);
    Send(M);
}

void UActorSyncWorld::Handle(const Json& M)
{
    const FString Kind=M->GetStringField(TEXT("kind"));
    const FString Id=M->GetStringField(TEXT("id"));
    const FString Sid=M->GetStringField(TEXT("session"));
    const auto* Settings=GetDefault<UActorSyncSettings>();
    if (M->GetNumberField(TEXT("v"))!=1 || M->GetStringField(TEXT("world"))!=Settings->WorldId)
    {
        Failed=true;
        return;
    }
    if (Kind==TEXT("welcome") && Session.IsEmpty() && !Sid.IsEmpty())
    {
        Session=Sid;
        Contracts=ActorSyncFields::Child(M,TEXT("field_bindings"));
        Heartbeat=M->GetNumberField(TEXT("heartbeat"))/1000.;
        Interval=M->GetNumberField(TEXT("interval"))/1000.;
        LeaseSeconds=M->GetNumberField(TEXT("lease"))/1000.;
        Offset=M->GetNumberField(TEXT("at"))-TimeNow()*1000.;
        Notify(TEXT("synchronizing"));
        return;
    }
    if (Session!=Sid) { Failed=true; return; }
    if (Kind==TEXT("error"))
    {
        FString Reason=M->GetStringField(TEXT("reason"));
        Reject(Reason);
        if (Reason==TEXT("stale_baseline") || Reason==TEXT("unavailable") || Reason==TEXT("oversize"))
        {
            const auto* Key=Requested.FindKey(M->GetStringField(TEXT("ref")));
            if (Key)
            {
                const FString Group=*Key;
                Requested.Remove(Group);
                if (Reason==TEXT("stale_baseline")) TryAcquire();
                else if (Reason==TEXT("unavailable")) Unavailable.Add(Group);
                else Paused.Add(Group);
            }
            return;
        }
        if (Reason!=TEXT("id_conflict") && Reason!=TEXT("invalid_event") && Reason!=TEXT("unknown_command") && !Reason.StartsWith(TEXT("creation_"))) Failed=true;
    }
    else if (Kind==TEXT("begin"))
    {
        Staged.Empty();
        Staging=true;
        int64 Baseline, Count;
        if (!M->TryGetNumberField(TEXT("rev"),Baseline) || !M->TryGetNumberField(TEXT("count"),Count)
            || !Cursor.Begin(Baseline,Count)) Failed=true;
    }
    else if (Kind==TEXT("item") && Staging)
    {
        const auto E=M->GetObjectField(TEXT("entity"));
        if (!E) { Failed=true; return; }
        const FString Key=E->GetStringField(TEXT("entity_id"));
        if (Key.IsEmpty() || !Cursor.Item(Staged.Contains(Key))) { Failed=true; return; }
        Staged.Add(Key,E);
    }
    else if (Kind==TEXT("end") && Staging)
    {
        int64 EndRevision;
        if (!M->TryGetNumberField(TEXT("rev"),EndRevision) || !Cursor.Commit(EndRevision))
        {
            Reject(TEXT("incomplete snapshot"));
            Failed=true;
            return;
        }
        Entities=MoveTemp(Staged);
        Reconcile();
        Staging=false;
        if (Failed) return;
        auto Ready=ActorWire::Message(TEXT("ready"));
        Ready->SetStringField(TEXT("ref"),Id);
        Send(Ready);
        Notify(TEXT("ready"));
        Backoff=.25;
        TryAcquire();
    }
    else if (Kind==TEXT("created"))
    {
        OnStatus.Broadcast(M->GetStringField(TEXT("ref"))+TEXT(" created ")+M->GetStringField(TEXT("entity_id")));
    }
    else if (Kind==TEXT("poses") && !Staging && Cursor.Revision()==M->GetNumberField(TEXT("rev")))
    {
        const auto Bodies=M->GetObjectField(TEXT("bodies"));
        if (!Bodies) { Failed=true; return; }
        for (const auto& Pair:Bodies->Values)
        {
            const FString EntityId(*Pair.Key);
            auto* C=Bindings.FindRef(EntityId).Get();
            if (!C || C->PhysicsOwner) continue;
            auto Motion=Pair.Value->AsObject();
            FVector P;
            if (!Motion || Motion->GetStringField(TEXT("frame"))!=TEXT("world") || Motion->GetNumberField(TEXT("origin"))!=0 ||
                !VectorField(Motion,TEXT("p"),P)) { Failed=true; return; }
            const auto& Q=Motion->GetArrayField(TEXT("q"));
            if (Q.Num()!=4) { Failed=true; return; }
            FQuat R(Q[0]->AsNumber(),Q[1]->AsNumber(),Q[2]->AsNumber(),Q[3]->AsNumber());
            if (!R.IsNormalized() || R.ContainsNaN()) { Failed=true; return; }
            Targets.Add(EntityId,FTransform(R,ActorSyncSpace::Local(P,FVector(GetWorld()->OriginLocation))));
        }
    }
    else if (Kind==TEXT("put") || Kind==TEXT("delete") || Kind==TEXT("leave") || Kind==TEXT("cursor"))
    {
        int64 Rev;
        if (!M->TryGetNumberField(TEXT("rev"),Rev)) { Failed=true; return; }
        const auto Decision=Cursor.Delta(Rev);
        if (Decision==FActorSyncCursor::EDelta::Ignore) return;
        if (Decision==FActorSyncCursor::EDelta::Refresh)
        {
            if (Leases.Num()) { Failed=true; return; }
            Staging=true;
            Send(ActorWire::Message(TEXT("refresh")));
            return;
        }
        if (Kind==TEXT("cursor")) return;
        if (Kind==TEXT("delete") || Kind==TEXT("leave")) Entities.Remove(M->GetStringField(TEXT("entity_id")));
        else
        {
            auto E=M->GetObjectField(TEXT("entity"));
            if (!E) { Failed=true; return; }
            Entities.Add(E->GetStringField(TEXT("entity_id")),E);
        }
        Reconcile();
    }
    else if (Kind==TEXT("grant"))
    {
        FString Group=M->GetStringField(TEXT("group"));
        const auto Bodies=M->GetObjectField(TEXT("bodies"));
        FString Request;
        if (!Requested.RemoveAndCopyValue(Group,Request) || Request!=M->GetStringField(TEXT("ref"))
            || !Bodies || !Cursor.Ready() || Staging || Paused.Contains(Group)
            || !ActorSyncSpace::LeaseSafe(TimeNow(),LastAck,LeaseSeconds)) { Failed=true; return; }
        int32 Count=0;
        for (const auto& E:Entities)
        {
            if (GroupFor(E.Key)!=Group) continue;
            auto* C=Bindings.FindRef(E.Key).Get();
            FString Error;
            const auto Values=ActorSyncFields::Child(ActorSyncFields::Child(M,TEXT("properties")),E.Key);
            if (C && !ActorSyncFields::Install(*C,Contracts,Values,true,Error))
            {
                Reject(Error);
                Failed=true;
                return;
            }
            if (!C || !C->RequestPhysics || !Apply(C,Bodies->GetObjectField(E.Key),true))
            {
                Reject(TEXT("handoff failed ")+E.Key);
                Failed=true;
                return;
            }
            Targets.Remove(E.Key);
            ++Count;
        }
        if (!Count || Count!=Bodies->Values.Num()) { Failed=true; return; }
        auto& Lease=Leases.Add(Group);
        Lease.Token=M->GetStringField(TEXT("token"));
        Lease.LastAt=M->GetNumberField(TEXT("at"));
    }
    else if (Kind==TEXT("released"))
    {
        const FString Group=M->GetStringField(TEXT("group"));
        auto* Lease=Leases.Find(Group);
        if (Lease && Lease->Final && Lease->Final->GetStringField(TEXT("id"))==M->GetStringField(TEXT("ref")))
        {
            Leases.Remove(Group);
            TryAcquire();
        }
    }
    else if (Kind==TEXT("pong") && M->GetStringField(TEXT("ref"))==PingId)
    {
        RoundTripMs=static_cast<float>((TimeNow()-SentPing)*1000.);
        LastAck=SentPing;
        Offset=M->GetNumberField(TEXT("at"))+RoundTripMs*.5-TimeNow()*1000.;
    }
    else if (Kind==TEXT("command"))
    {
        const FString Target=M->GetStringField(TEXT("entity_id"));
        auto* C=Bindings.FindRef(Target).Get();
        const auto Args=M->GetObjectField(TEXT("args"));
        double Expected=0;
        if (!Cursor.Ready() || Staging || !C || !Args || !C->OnCommand.IsBound() || M->GetStringField(TEXT("name"))!=TEXT("begin_capture")
            || (M->TryGetNumberField(TEXT("expected"),Expected) && C->Revision!=Expected))
        {
            Complete(Id,TEXT("rejected"));
            return;
        }
        if (ServerTime()>=M->GetNumberField(TEXT("deadline"))) { Complete(Id,TEXT("expired")); return; }
        auto Ack=ActorWire::Message(TEXT("receipt"));
        Ack->SetStringField(TEXT("ref"),Id);
        Send(Ack);
        C->OnCommand.Broadcast(Id,TEXT("begin_capture"),Args->GetStringField(TEXT("target_id")));
    }
    else if (Kind==TEXT("committed"))
    {
        FString Ref=M->GetStringField(TEXT("ref"));
        if (Outbox.Contains(Ref))
        {
            if (IFileManager::Get().Delete(*(Folder/(Ref+TEXT(".json"))))) Outbox.Remove(Ref);
            OnStatus.Broadcast(Ref+TEXT(" ")+M->GetStringField(TEXT("result")));
        }
    }
}

void UActorSyncWorld::Tick(float DeltaTime)
{
    if (!Started) return;
    const auto* Settings=GetDefault<UActorSyncSettings>();
    const double Now=TimeNow();
    if (!Link)
    {
        if (Now<NextTry) return;
        FString Key=Settings->LocalDemo ? TEXT("local-demo") : FPlatformMisc::GetEnvironmentVariable(*Settings->CredentialVariable);
        if (Key.IsEmpty()) { Reject(TEXT("missing credential")); NextTry=Now+10; return; }
        Failed=false;
        Notify(TEXT("connecting"));
        Link=MakeShared<FActorSyncLink,ESPMode::ThreadSafe>();
        Async(EAsyncExecution::Thread,[Worker=Link,Port=Settings->Port](){ Worker->Run(Port); });
        auto Hello=ActorWire::Message(TEXT("hello"));
        auto Versions=MakeShared<FJsonObject>();
        Versions->SetNumberField(TEXT("vessel"),1);
        for (const auto& T:Settings->Versions) Versions->SetNumberField(T.Key,T.Value);
        Hello->SetNumberField(TEXT("field_bindings"),1);
        Hello->SetBoolField(TEXT("poses"),true);
        Hello->SetObjectField(TEXT("schemas"),Versions);
        Hello->SetStringField(TEXT("role"),TEXT("physics"));
        Hello->SetStringField(TEXT("key"),Key);
        Send(Hello);
        LastAck=Now;
        NextPing=Now;
        return;
    }
    if (Link->Done || !ActorSyncSpace::LeaseSafe(Now,LastAck,LeaseSeconds) || Failed)
    {
        Disconnect();
        return;
    }
    Json Data;
    for (int32 I=0; I<128 && Link->In.Dequeue(Data); ++I)
    {
        --Link->Incoming;
        Handle(Data);
        if (Failed || !ActorSyncSpace::LeaseSafe(TimeNow(),LastAck,LeaseSeconds)) { Disconnect(); return; }
    }
    if (Session.IsEmpty()) return;
    if (Now>=NextPing)
    {
        auto Ping=ActorWire::Message(TEXT("ping"));
        PingId=Ping->GetStringField(TEXT("id"));
        SentPing=Now;
        Send(Ping);
        NextPing=Now+Heartbeat;
    }
    if (Status!=TEXT("ready")) return;
    for (const auto& Pair:Targets)
    {
        auto* C=Bindings.FindRef(Pair.Key).Get();
        if (auto* Body=Root(C); Body && !C->PhysicsOwner)
        {
            const FVector P=Body->GetComponentLocation(), Target=Pair.Value.GetLocation();
            const double Alpha=FVector::DistSquared(P,Target)>25000000. ? 1. : FMath::Clamp(DeltaTime/Interval,0.,1.);
            Body->SetWorldLocationAndRotation(FMath::Lerp(P,Target,Alpha),FQuat::Slerp(Body->GetComponentQuat(),Pair.Value.GetRotation(),Alpha));
        }
    }
    if (Now>=NextReport)
    {
        for (const auto& E:Outbox) Send(E.Value);
        NextReport=Now+2;
    }
    if (Now>=NextSend)
    {
        for (auto& L:Leases)
        {
            if (!L.Value.Final) Checkpoint(L.Key,false);
            else if (Now>=L.Value.Retry)
            {
                Send(L.Value.Final);
                L.Value.Retry=Now+.5;
            }
        }
        NextSend=Now+Interval;
    }
#if !UE_BUILD_SHIPPING
    if (GEngine && Settings->LocalDemo)
        GEngine->AddOnScreenDebugMessage(static_cast<uint64>(GetUniqueID()),.2f,FColor::Cyan,
            FString::Printf(TEXT("Sync v1 %s %s %s | %d bound, %d grants | %.1f ms | queues %d/%d, coalesced %d | %s"),
            *Settings->WorldId,*Session,*Status,BindingCount,Leases.Num(),RoundTripMs,
            Link->Incoming.Load(),Link->Outgoing.Load(),Link->Coalesced,*LastError));
#endif
}
