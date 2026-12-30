#pragma once

#include "CoreMinimal.h"
#include "Components/ActorComponent.h"
#include "Engine/DeveloperSettings.h"
#include "GameFramework/Actor.h"
#include "Subsystems/WorldSubsystem.h"
#include "Dom/JsonObject.h"
#include "ActorSyncCursor.h"
#include "ActorSyncHeartbeat.h"
#include "ActorSync.generated.h"

UCLASS(Config=Game, DefaultConfig, meta=(DisplayName="Actor Sync"))
class ACTORSYNC_API UActorSyncSettings : public UDeveloperSettings
{
    GENERATED_BODY()
public:
    UPROPERTY(Config, EditAnywhere, Category="Session") bool Enabled = false;
    UPROPERTY(Config, EditAnywhere, Category="Session") bool LocalDemo = false;
    UPROPERTY(Config, EditAnywhere, Category="Session") FString WorldId = TEXT("demo");
    UPROPERTY(Config, EditAnywhere, Category="Session") int32 Port = 4141;
    UPROPERTY(Config, EditAnywhere, Category="Session") FString CredentialVariable = TEXT("ACTOR_SYNC_KEY");
    UPROPERTY(Config, EditAnywhere, Category="Bindings") TMap<FString,TSoftClassPtr<AActor>> Classes;
    UPROPERTY(Config, EditAnywhere, Category="Bindings") TMap<FString,int32> Versions;
};

UENUM(BlueprintType)
enum class EActorSyncWriter : uint8 { Unset, Elixir, UnrealWhileGranted };

USTRUCT(BlueprintType)
struct ACTORSYNC_API FActorSyncBinding
{
    GENERATED_BODY()
    UPROPERTY(EditAnywhere, BlueprintReadOnly, Category="Sync") FString Field;
    UPROPERTY(EditAnywhere, BlueprintReadOnly, Category="Sync") FName Property;
    UPROPERTY(EditAnywhere, BlueprintReadOnly, Category="Sync") EActorSyncWriter Writer = EActorSyncWriter::Unset;

    FActorSyncBinding() = default;
    FActorSyncBinding(const FString& Key, FName Target, EActorSyncWriter Authority)
        : Field(Key), Property(Target), Writer(Authority) {}
};

// Flat, explicitly named scalar arguments. The host validates its declared
// schema. No wire name is ever used for reflected function dispatch.
USTRUCT(BlueprintType)
struct ACTORSYNC_API FActorSyncArguments
{
    GENERATED_BODY()
    UPROPERTY(EditAnywhere, BlueprintReadWrite, Category="Sync") TMap<FString,FString> Strings;
    UPROPERTY(EditAnywhere, BlueprintReadWrite, Category="Sync") TMap<FString,double> Numbers;
    UPROPERTY(EditAnywhere, BlueprintReadWrite, Category="Sync") TMap<FString,bool> Flags;
};

DECLARE_DYNAMIC_MULTICAST_DELEGATE_ThreeParams(FSyncCommand, FString, RequestId, FString, Name, const FActorSyncArguments&, Arguments);
DECLARE_DYNAMIC_MULTICAST_DELEGATE_OneParam(FSyncNotice, FString, Detail);

UCLASS(ClassGroup=Networking, meta=(BlueprintSpawnableComponent))
class ACTORSYNC_API UActorSyncComponent : public UActorComponent
{
    GENERATED_BODY()
public:
    UPROPERTY(EditAnywhere, BlueprintReadWrite, Category="Sync", meta=(ExposeOnSpawn=true)) FString PersistentId;
    UPROPERTY(EditAnywhere, BlueprintReadWrite, Category="Sync") FString TypeKey;
    // A field-only child never contributes motion. The game decides how to
    // attach it to BoundParent in the bound notification.
    UPROPERTY(EditAnywhere, BlueprintReadOnly, Category="Sync") bool AttachedFields = false;
    UPROPERTY(BlueprintReadOnly, Category="Sync") FString ParentId;
    UPROPERTY(BlueprintReadOnly, Category="Sync") TObjectPtr<AActor> BoundParent;
    UPROPERTY(BlueprintReadOnly, Category="Sync") bool HasGrant = false;
    UPROPERTY(EditAnywhere, BlueprintReadWrite, Category="Sync") bool RequestPhysics = true;
    UPROPERTY(EditAnywhere, BlueprintReadOnly, Category="Sync") TArray<FActorSyncBinding> Bindings;
    UPROPERTY(BlueprintReadOnly, Category="Sync") bool Bound = false;
    UPROPERTY(BlueprintReadOnly, Category="Sync") bool PhysicsOwner = false;
    UPROPERTY(EditAnywhere, BlueprintReadOnly, Category="Sync") TArray<FString> Commands;
    UPROPERTY(EditAnywhere, BlueprintReadOnly, Category="Sync") TArray<FString> Events;
    UPROPERTY(BlueprintReadOnly, Category="Sync") int64 Revision = 0;
    UPROPERTY(BlueprintAssignable, Category="Sync") FSyncCommand OnCommand;
    UPROPERTY(BlueprintAssignable, Category="Sync") FSyncNotice OnState;
    UFUNCTION(BlueprintCallable, Category="Sync") FString ReportEvent(const FString& EventName, const FActorSyncArguments& Arguments);
    UFUNCTION(BlueprintCallable, Category="Sync") void Complete(const FString& RequestId, const FString& Result);
    UFUNCTION(BlueprintCallable, Category="Sync") void ReleasePhysics();
    UFUNCTION(BlueprintCallable, Category="Sync") void AcquirePhysics();
    // Compare only bound Elixir properties. Returns the mismatch count,
    // or -1 when a current authoritative baseline is unavailable.
    UFUNCTION(BlueprintCallable, Category="Sync|Diagnostics") int32 ValidateBindingsNow();
    virtual void OnRegister() override;
    virtual void BeginPlay() override;
    virtual void EndPlay(const EEndPlayReason::Type Reason) override;
    virtual void OnUnregister() override;
};

struct FActorSyncLink;
struct FSyncLease
{
    FString Token;
    int64 Sequence = 0;
    double Retry = 0;
    double LastAt = 0;
    TSharedPtr<FJsonObject> Final;
};

UCLASS()
class ACTORSYNC_API UActorSyncWorld : public UTickableWorldSubsystem
{
    GENERATED_BODY()
public:
    virtual bool DoesSupportWorldType(EWorldType::Type Type) const override;
    virtual void OnWorldBeginPlay(UWorld& World) override;
    virtual void Deinitialize() override;
    virtual void Tick(float DeltaTime) override;
    virtual TStatId GetStatId() const override;
    UPROPERTY(BlueprintReadOnly, Category="Sync") FString Status;
    UPROPERTY(BlueprintReadOnly, Category="Sync") FString Session;
    UPROPERTY(BlueprintReadOnly, Category="Sync") FString LastError;
    UPROPERTY(BlueprintReadOnly, Category="Sync") int32 BindingCount = 0;
    UPROPERTY(BlueprintReadOnly, Category="Sync") int32 MaxGroups = 0;
    UPROPERTY(BlueprintReadOnly, Category="Sync") int32 DeferredGroups = 0;
    UPROPERTY(BlueprintReadOnly, Category="Sync") float RoundTripMs = 0;
    UPROPERTY(BlueprintAssignable, Category="Sync") FSyncNotice OnStatus;
    UFUNCTION(BlueprintCallable, Category="Sync") void RequestCreation(const FString& RequestId, const FString& TypeKey);
    int32 ValidateBindingsNow(UActorSyncComponent* C);
    void Register(UActorSyncComponent* C);
    void Unregister(UActorSyncComponent* C);
    FString Report(UActorSyncComponent* C, const FString& Event, const FActorSyncArguments& Arguments);
    void Complete(const FString& Request, const FString& Result);
    void Release(const FString& Group);
    void Resume(const FString& Group);
    FString GroupFor(const FString& Id) const;
private:
    using Json = TSharedPtr<FJsonObject>;
    using Weak = TWeakObjectPtr<UActorSyncComponent>;
    TSharedPtr<FActorSyncLink, ESPMode::ThreadSafe> Link;
    TMap<FString,Weak> Bindings;
    TMap<FString,TMap<FString,double>> NextDriftWarning;
    TMap<FString,Weak> Placed;
    TSet<TWeakObjectPtr<AActor>> Spawned;
    TMap<FString,Json> Entities, Staged, Outbox;
    Json Contracts;
    TMap<FString,FSyncLease> Leases;
    TMap<FString,FString> Requested;
    TSet<FString> Paused;
    TSet<FString> Unavailable;
    TMap<FString,FTransform> Targets;
    TMap<FString,TSet<FString>> Members;
    void IndexGroups();
    FString Folder;
    TActorSyncHeartbeat<FString> Pings;
    double NextAcquire=0.;
    bool RetryAcquire=false;
    double NextTry=0, Backoff=.25, NextSend=0, NextPing=0, Offset=0, NextReport=0;
    double Heartbeat=1, Interval=.1, LeaseSeconds=5;
    FActorSyncCursor Cursor;
    bool Started=false, Staging=false, Failed=false, Reconciling=false;
    void Notify(const FString& State);
    void Reject(const FString& Reason);
    void Disconnect();
    void Handle(const Json& Message);
    void Send(const Json& Message, bool Motion=false);
    void Reconcile();
    void Drop(const FString& Id);
    void TryAcquire();
    void Checkpoint(const FString& Group, bool Final);
    double ServerTime() const;
};
