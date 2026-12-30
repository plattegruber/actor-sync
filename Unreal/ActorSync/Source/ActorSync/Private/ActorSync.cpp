#include "ActorSync.h"
#include "ActorSyncFields.h"
#include "Link.h"
#include "ActorSyncSpace.h"
#include "Components/PrimitiveComponent.h"
#include "Engine/World.h"
#include "Engine/Engine.h"
#include "Misc/SecureHash.h"
#include "HAL/FileManager.h"
#include "Misc/FileHelper.h"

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
        if (!IsValid(C)) return;
        if (!C->AttachedFields)
            if (auto* Body = Root(C)) Body->SetSimulatePhysics(false);
        C->PhysicsOwner = false;
        C->HasGrant = false;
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
FString UActorSyncComponent::ReportEvent(const FString& EventName, const FActorSyncArguments& Arguments)
{
    if (auto* S=Service(this)) return S->Report(this,EventName,Arguments);
    return {};
}
void UActorSyncComponent::Complete(const FString& Id,const FString& Result)
{
    if (auto* S=Service(this)) S->Complete(Id,Result);
}
void UActorSyncComponent::AcquirePhysics()
{
    if (AttachedFields) return;
    RequestPhysics=true;
    if (auto* S=Service(this)) S->Resume(S->GroupFor(PersistentId));
}
void UActorSyncComponent::ReleasePhysics()
{
    if (AttachedFields) return;
    RequestPhysics=false;
    if (auto* S=Service(this)) S->Release(S->GroupFor(PersistentId));
}

int32 UActorSyncComponent::ValidateBindingsNow()
{
    if (auto* S=Service(this)) return S->ValidateBindingsNow(this);
    return -1;
}

int32 UActorSyncWorld::ValidateBindingsNow(UActorSyncComponent* C)
{
    // Use the currently installed entity, never a cached copy from a grant
    // or an earlier connection. No wire operation or reconciliation here.
    if (!IsValid(C) || !C->Bound || !IsValid(C->GetOwner()) || Failed || Staging ||
        !Cursor.Ready() || Session.IsEmpty() || Bindings.FindRef(C->PersistentId).Get()!=C)
        return -1;
    const Json E=Entities.FindRef(C->PersistentId);
    if (!E || C->Revision!=E->GetNumberField(TEXT("rev"))) return -1;
    return ActorSyncFields::CheckDrift(*C,C->GetOwner(),Contracts,ActorSyncFields::Child(E,TEXT("fields")),
        TimeNow(),NextDriftWarning.FindOrAdd(C->PersistentId));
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
    Pings.Reset(0.);
    RoundTripMs=0;
    Contracts.Reset();
    Cursor = FActorSyncCursor{};
    Targets.Empty();
    Members.Empty();
    Leases.Empty();
    Entities.Empty();
    Staged.Empty();
    Requested.Empty();
    MaxGroups=DeferredGroups=0;
    NextAcquire=0.;
    RetryAcquire=false;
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
    TArray<FString> Dependents;
    for (const auto& Pair : Bindings)
        if (auto* Child=Pair.Value.Get(); Child && Child->ParentId==Id) Dependents.Add(Pair.Key);
    for (const auto& ChildId : Dependents) Drop(ChildId);
}
void UActorSyncWorld::Drop(const FString& Id)
{
    Targets.Remove(Id);
    NextDriftWarning.Remove(Id);
    Weak Old;
    if (!Bindings.RemoveAndCopyValue(Id,Old)) return;
    BindingCount=Bindings.Num();
    if (auto* C=Old.Get())
    {
        PhysicsOff(C);
        C->Bound=false;
        C->BoundParent=nullptr;
        C->ParentId.Empty();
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
    // Bind the physical actors first, regardless of snapshot/map order.
    TArray<FString> Ordered, Children;
    for (const auto& Pair : Entities)
    {
        if (Pair.Value->HasField(TEXT("parent_id"))) Children.Add(Pair.Key);
        else Ordered.Add(Pair.Key);
    }
    Ordered.Append(Children);
    for (const auto& Id : Ordered)
    {
        const Json E=Entities.FindRef(Id);
        const FString Type=E->GetStringField(TEXT("type"));
        FString ParentId;
        const bool Child=E->TryGetStringField(TEXT("parent_id"),ParentId);
        auto* Parent=Child ? Bindings.FindRef(ParentId).Get() : nullptr;
        if (Child && (!Parent || Parent->AttachedFields || !IsValid(Parent->GetOwner()) ||
                      GroupFor(Id)!=GroupFor(ParentId) || E->HasField(TEXT("motion"))))
        {
            Drop(Id);
            Reject(TEXT("parent pending ")+ParentId+TEXT(" for ")+Id);
            continue;
        }
        auto* C=Bindings.FindRef(Id).Get();
        if (!C) C=Placed.FindRef(Id).Get();
        if (!C && E->GetStringField(TEXT("binding"))==TEXT("spawn_if_missing"))
        {
            UClass* Class=nullptr;
            if (auto* Ref=Settings->Classes.Find(Type)) Class=Ref->LoadSynchronous();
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
        if (!C || C->TypeKey!=Type || C->AttachedFields!=Child || (!Child && !Root(C)))
        {
            Reject(Type+TEXT(" binding pending ")+Id+TEXT(" (check class, root and Attached Fields)"));
            if (C && !C->Bound && Spawned.Remove(C->GetOwner())) C->GetOwner()->Destroy();
            continue;
        }
        AActor* ParentActor=Parent ? Parent->GetOwner() : nullptr;
        if (C->Bound && C->Revision==E->GetNumberField(TEXT("rev")) &&
            C->BoundParent.Get()==ParentActor && !Staging) continue;
        FString Error;
        if (!ActorSyncFields::Install(*C,Contracts,ActorSyncFields::Child(E,TEXT("fields")),false,Error))
        {
            Reject(Error);
            if (C->Bound) Failed=true;
            else if (Spawned.Remove(C->GetOwner())) C->GetOwner()->Destroy();
            continue;
        }
        Targets.Remove(Id);
        if (!Child && !C->PhysicsOwner && !Apply(C,E->GetObjectField(TEXT("motion")),false))
        {
            Failed=true;
            Reject(TEXT("invalid baseline ")+Id);
            continue;
        }
        Bindings.Add(Id,C);
        C->GetOwner()->SetActorHiddenInGame(false);
        C->ParentId=ParentId;
        C->BoundParent=ParentActor;
        C->Bound=true;
        C->Revision=static_cast<int64>(E->GetNumberField(TEXT("rev")));
        C->OnState.Broadcast(TEXT("bound"));
    }
    BindingCount=Bindings.Num();
    if (!Staging && Status==TEXT("ready")) TryAcquire();
}
void UActorSyncWorld::TryAcquire()
{
    if (!Cursor.Ready() || Staging || Failed) return;
    const double Now=TimeNow();
    if (Now<NextAcquire) { RetryAcquire=true; return; }
    RetryAcquire=false;
    TSet<FString> Groups, Missing;
    for (const auto& Pair:Entities)
    {
        FString Group=GroupFor(Pair.Key);
        Groups.Add(Group);
        bool Grounded=false;
        Pair.Value->TryGetBoolField(TEXT("grounded"),Grounded);
        auto* C=Bindings.FindRef(Pair.Key).Get();
        if (!C || (!C->AttachedFields && !C->RequestPhysics) || Grounded) Missing.Add(Group);
    }
    // Keep admission bursts within the control budget. Count in-flight
    // acquires, without disturbing any already-granted group.
    int32 Sent=0, Deferred=0;
    for (const auto& Group:Groups)
    {
        if (Missing.Contains(Group) || Requested.Contains(Group) || Leases.Contains(Group) || Paused.Contains(Group) || Unavailable.Contains(Group)) continue;
        if (Leases.Num()+Requested.Num()>=MaxGroups) { ++Deferred; continue; }
        if (Sent>=16) { RetryAcquire=true; break; }
        ++Sent;
        auto M=ActorWire::Message(TEXT("acquire"));
        M->SetStringField(TEXT("group"),Group);
        M->SetNumberField(TEXT("rev"),Cursor.Revision());
        Requested.Add(Group,M->GetStringField(TEXT("id")));
        Send(M);
    }
    if (Sent) NextAcquire=Now+.25;
    const int32 Previous=DeferredGroups;
    DeferredGroups=Deferred;
    if (Deferred && Deferred!=Previous)
        Reject(FString::Printf(TEXT("capacity: %d groups deferred, limit %d"),Deferred,MaxGroups));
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
        if (!C || !C->HasGrant) { Failed=true; return; }
        if (!ActorSyncFields::Capture(*C,*Properties))
        {
            Reject(TEXT("invalid properties for ")+EntityId);
            Failed=true;
            return;
        }
        if (!C->AttachedFields)
        {
            auto* Body=Root(C);
            if (!Body || !C->PhysicsOwner) { Failed=true; return; }
            Bodies->SetObjectField(EntityId,Capture(Body,At));
        }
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

FString UActorSyncWorld::Report(UActorSyncComponent* C,const FString& Event,const FActorSyncArguments& Arguments)
{
    if (!IsValid(C) || !C->Bound || !C->Events.Contains(Event) || Outbox.Num()>=128)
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
    for (const auto& Pair : Arguments.Strings) Args->SetStringField(Pair.Key,Pair.Value);
    for (const auto& Pair : Arguments.Numbers)
    {
        if (Args->HasField(Pair.Key) || !FMath::IsFinite(Pair.Value) || FMath::Abs(Pair.Value)>9007199254740991.)
        {
            Reject(TEXT("invalid event argument ")+Pair.Key);
            return {};
        }
        Args->SetNumberField(Pair.Key,Pair.Value);
    }
    for (const auto& Pair : Arguments.Flags)
    {
        if (Args->HasField(Pair.Key)) { Reject(TEXT("duplicate event argument ")+Pair.Key); return {}; }
        Args->SetBoolField(Pair.Key,Pair.Value);
    }
    M->SetObjectField(TEXT("args"),Args);
    const FString Path=Folder/(Id+TEXT(".json"));
    const FString Encoded=ActorWire::Encode(M);
    if (FTCHARToUTF8(*Encoded).Length()>64000) { Reject(TEXT("event too large")); return {}; }
    if (!FFileHelper::SaveStringToFile(Encoded,*(Path+TEXT(".tmp")),FFileHelper::EEncodingOptions::ForceUTF8WithoutBOM)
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
        if (!M->TryGetNumberField(TEXT("max_groups"),MaxGroups)) MaxGroups=MAX_int32;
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
        FString SchemaType;
        int32 HostVersion, ClientVersion;
        if (Reason==TEXT("schema") && M->TryGetStringField(TEXT("type"),SchemaType) &&
            M->TryGetNumberField(TEXT("host_version"),HostVersion))
        {
            const FString Offered=M->TryGetNumberField(TEXT("client_version"),ClientVersion)
                ? FString::FromInt(ClientVersion) : TEXT("missing");
            Reject(FString::Printf(TEXT("schema %s host %d client %s"),*SchemaType,HostVersion,*Offered));
        }
        else Reject(Reason);
        if (Reason==TEXT("stale_baseline") || Reason==TEXT("unavailable") || Reason==TEXT("oversize") || Reason==TEXT("capacity"))
        {
            const auto* Key=Requested.FindKey(M->GetStringField(TEXT("ref")));
            if (Key)
            {
                const FString Group=*Key;
                Requested.Remove(Group);
                if (Reason==TEXT("unavailable")) Unavailable.Add(Group);
                else if (Reason==TEXT("oversize")) Paused.Add(Group);
                else if (Reason==TEXT("capacity")) MaxGroups=Leases.Num();
                RetryAcquire=true;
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
            if (!C || C->AttachedFields || C->PhysicsOwner) continue;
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
            || !Pings.Safe(TimeNow(),LeaseSeconds)) { Failed=true; return; }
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
            if (C && C->AttachedFields)
            {
                if (!IsValid(C->BoundParent.Get()) || Bodies->HasField(E.Key)) { Failed=true; return; }
                C->HasGrant=true;
                continue;
            }
            if (!C || !C->RequestPhysics || !Apply(C,Bodies->GetObjectField(E.Key),true))
            {
                Reject(TEXT("handoff failed ")+E.Key);
                Failed=true;
                return;
            }
            C->HasGrant=true;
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
    else if (Kind==TEXT("pong"))
    {
        const double Received=TimeNow();
        double Rtt=0.;
        if (!Pings.Acknowledge(M->GetStringField(TEXT("ref")),Received,LeaseSeconds,Rtt)) return;
        RoundTripMs=static_cast<float>(Rtt*1000.);
        Offset=M->GetNumberField(TEXT("at"))+Rtt*500.-Received*1000.;
    }
    else if (Kind==TEXT("command"))
    {
        const FString Target=M->GetStringField(TEXT("entity_id"));
        auto* C=Bindings.FindRef(Target).Get();
        const auto Args=M->GetObjectField(TEXT("args"));
        const FString Name=M->GetStringField(TEXT("name"));
        double Expected=0;
        if (!Cursor.Ready() || Staging || !C || !Args || !C->OnCommand.IsBound() || !C->Commands.Contains(Name)
            || (M->TryGetNumberField(TEXT("expected"),Expected) && C->Revision!=Expected))
        {
            Complete(Id,TEXT("rejected"));
            return;
        }
        if (ServerTime()>=M->GetNumberField(TEXT("deadline"))) { Complete(Id,TEXT("expired")); return; }
        FActorSyncArguments Arguments;
        for (const auto& Pair : Args->Values)
        {
            const FString Key(*Pair.Key);
            if (Pair.Value->Type==EJson::String) Arguments.Strings.Add(Key,Pair.Value->AsString());
            else if (Pair.Value->Type==EJson::Boolean) Arguments.Flags.Add(Key,Pair.Value->AsBool());
            else if (Pair.Value->Type==EJson::Number) Arguments.Numbers.Add(Key,Pair.Value->AsNumber());
            else { Complete(Id,TEXT("rejected")); return; }
        }
        auto Ack=ActorWire::Message(TEXT("receipt"));
        Ack->SetStringField(TEXT("ref"),Id);
        Send(Ack);
        C->OnCommand.Broadcast(Id,Name,Arguments);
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
        for (const auto& T:Settings->Versions) Versions->SetNumberField(T.Key,T.Value);
        Hello->SetNumberField(TEXT("field_bindings"),1);
        Hello->SetNumberField(TEXT("attached_fields"),1);
        Hello->SetBoolField(TEXT("poses"),true);
        Hello->SetObjectField(TEXT("schemas"),Versions);
        Hello->SetStringField(TEXT("role"),TEXT("physics"));
        Hello->SetStringField(TEXT("key"),Key);
        Send(Hello);
        Pings.Reset(Now);
        NextPing=Now;
        return;
    }
    if (Link->Done || !Pings.Safe(Now,LeaseSeconds) || Failed)
    {
        Disconnect();
        return;
    }
    Json Data;
    for (int32 I=0; I<128 && Link->In.Dequeue(Data); ++I)
    {
        --Link->Incoming;
        Handle(Data);
        if (Failed || !Pings.Safe(TimeNow(),LeaseSeconds)) { Disconnect(); return; }
    }
    if (Session.IsEmpty()) return;
    if (Now>=NextPing)
    {
        auto Ping=ActorWire::Message(TEXT("ping"));
        const double Sent=TimeNow();
        if (Pings.Track(Ping->GetStringField(TEXT("id")),Sent))
        {
            Send(Ping);
            NextPing=Sent+Heartbeat;
        }
    }
    if (Status!=TEXT("ready")) return;
    if (RetryAcquire && Now>=NextAcquire) TryAcquire();
    for (const auto& Pair:Targets)
    {
        auto* C=Bindings.FindRef(Pair.Key).Get();
        if (auto* Body=Root(C); Body && !C->AttachedFields && !C->PhysicsOwner)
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
