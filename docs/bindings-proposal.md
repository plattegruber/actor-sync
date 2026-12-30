# Explicit field bindings and ownership

The migration for [#7](https://github.com/plattegruber/actor-sync/issues/7) changes both public APIs. The server and independent TCP peer exercise the flow below. Testers [verified the standalone C++ example](https://github.com/plattegruber/actor-sync/issues/7#issuecomment-8209760571) on UE 5.9. [Win64 testers verified mounted recovery on da40a91](https://github.com/plattegruber/actor-sync/issues/8#issuecomment-8210023400). [The two-child runner passed on 7f4d9fb](https://github.com/plattegruber/actor-sync/issues/8#issuecomment-8210310011).

## Upgrade from the vessel-specific API

1. Stop gameplay, release active grants, back up the host store and retain the pending event outbox. Update both peers. The example vessel record keeps the same persistent ID, wire fields and schema version.
2. Replace any Elixir field map with a list of triples. The vessel uses `[{"callsign", :string, :elixir}, {"mission", :string, :elixir}]`. Use `[]` for a type without fields. A map, missing writer or duplicate field fails at startup.
3. Register each class in **Classes** and each version in **Versions**. Specify **Type Key** explicitly on every component. Local Demo no longer registers a class. The [vessel header](../test/Probe/Source/Probe/ProbeVessel.h) and [implementation](../test/Probe/Source/Probe/ProbeVessel.cpp) now live in the game. Reparent any Blueprint that used the old plugin class to your game class and reconnect Callsign, Mission, Cargo Arrived and Cable Snapped on the Actor.
4. Declare permitted command and event names on the component. Replace the old On Command target string with the `target_id` entry in Arguments → Strings. The vessel's `begin_capture` handler sets a local target and completes the request. The library never invokes a function by its wire name.

Read the working examples together.

- [Elixir tank schema and creation](../examples/tank.exs) and [host registration and policy](../examples/demo.exs), [startup](../examples/run.exs) and [test edits](../test/driver.exs)
- [Unreal Actor properties](../test/Probe/Source/Probe/FuelTank.h), [explicit bindings](../test/Probe/Source/Probe/FuelTank.cpp) and [example registration and actuator](../test/Probe/Source/Probe/Probe.cpp)
- [Independent TCP test](../test/tank.py) and [local engine runner](../LOCAL-UNREAL.md)

## Who can write the actual valve?

| State | Writer for valve_actual_open |
|---|---|
| Headless, connected before a grant, released or expired | Elixir |
| Connected with an active grant for valve-1 | Unreal |
| Socket confirmed closed by the server | Elixir immediately, even while motion fallback is pending |
| Silent network failure | Unreal until the server fences the session at expiry |
| Reacquired after a fresh baseline | Unreal with a new token |

Fuel and the requested valve state always belong to Elixir. The host decides what value to assign on disconnect. If it does nothing, the saved value remains unchanged. The plugin never automatically opens or closes a valve on behalf of the host.

After a confirmed disconnect the host can change all three properties in one operation.

```elixir
ActorSync.put_fields(Demo.World, "tank-1", %{
  "fuel_liters" => 45.0,
  "valve_requested_open" => false,
  "valve_actual_open" => false
})
```

Check `ActorSync.status(Demo.World).field_owners["tank-1"]` for per-field writers. The write itself checks permission atomically. If a new grant has already started, the whole mixed update returns `{:error, :field_authority}`. No fields change. The separate `owners` map tracks motion. A disconnected group can still have motion reserved until lease expiry. This prevents a competing physics session without delaying property updates.

## One tank in world demo

The application allocates `tank-1` once and persists it. It belongs to a separate group, `valve-1`. The component binds to an existing identity and never creates an entity merely by appearing in a level. The application can reuse the same type for another tank with a different ID.

| Field | Value type | Owner property | Writer | Initial value |
|---|---|---|---|---|
| fuel_liters | finite double | FuelRemaining | Elixir | 80.0 |
| valve_requested_open | boolean | WantsValveOpen | Elixir | false |
| valve_actual_open | boolean | IsValveOpen | Unreal while granted | false |
| No binding | double | fuel_liters | Local only | -1.0 |

The last property deliberately has the same name as a schema field. It stays at -1.0 unless local gameplay changes it. No name matching, property scanning for exports or generated classes.

## Mounted tanks

Use a separate persistent child for equipment that can move between vehicles. Run `iex -S mix run examples/run.exs mounted` for a fresh two-entity demo in `demo.state.mounted`. On the first start the game creates `ship` and then calls the equivalent of the following.

```elixir
ActorSync.put(Demo.World, Demo.Tank.mounted("ship"))
# After both groups have released and the destination exists
ActorSync.reparent(Demo.World, "tank-1", "other-vehicle")
```

A child declares `parent_id` and omits motion, group and grounded. The host derives the group from the physical parent. The child keeps its ID, schema, fields and event history through a move. A move during a lease returns `{:error, :busy}`, including while a disconnected motion lease is still reserved. A physical parent with children cannot be deleted. Reparent or delete those children first. Nested children and switching an existing ID between independent physics and child mode are unsupported.

In Unreal register `AMountedFuelTank` for `fuel_tank` in place of the standalone class. For the Probe game the `-ProbeMounted` switch selects this class. The child has **Attached Fields** enabled. Its **Request Physics** setting is ignored. The game leaves the child non-simulating, disables its collision and attaches it 200 cm above the parent. The plugin binds physical Actors first and supplies **Parent Id** and **Bound Parent** before broadcasting **On State**. A child binds only while its parent is available. Check **Has Grant** for authority over delegated fields. **Physics Owner** stays false on a child. An ordinary body with Request Physics off still blocks group acquisition.

For Blueprint, use the tank bindings below and a movable, non-simulating root. Enable **Attached Fields**. On the `bound` notification compare **Get Attach Parent Actor** to **Bound Parent**. If different, use **Attach Actor To Actor**, choose your socket and set the relative transform once. Detach on `released` if appropriate. Field edits can trigger another `bound` notification, so leave an existing attachment alone. Control acquisition and release on the parent. The game chooses layout and collision policy.

The child appears as `:attached` in `ActorSync.status(Demo.World).owners`. Its `field_owners` follow the parent's grant. Elixir can edit its delegated values immediately after confirmed disconnect. Host motion updates and checkpoints never assign the child a world pose. Include all participating entities in the interest set for a grant. If the application needs a headless world transform for attached equipment, derive it from the parent and game-defined layout.

## Elixir application

Run `iex -S mix run examples/run.exs tank`. The two-entity example persists to `demo.state.tank`. The default single-vessel mode uses its own file. These are the complete tank declarations and policy from [examples/tank.exs](../examples/tank.exs).

```elixir
defmodule Demo.Tank do
  def schema do
    %{
      version: 1,
      binding: :spawn_if_missing,
      fields: [
        {"fuel_liters", :double, :elixir},
        {"valve_requested_open", :boolean, :elixir},
        {"valve_actual_open", :boolean, :unreal_while_granted}
      ],
      events: %{"request_refill" => %{"liters" => :double}},
      commands: %{}
    }
  end

  def new(motion) do
    Map.merge(initial(), %{
      "group" => "valve-1",
      "motion" => %{motion | "p" => [0, 20, 0], "v" => [0, 0, 0]}
    })
  end

  def mounted(parent_id), do: Map.put(initial(), "parent_id", parent_id)

  defp initial do
    %{
      "entity_id" => "tank-1",
      "type" => "fuel_tank",
      "fields" => %{
        "fuel_liters" => 80.0,
        "valve_requested_open" => false,
        "valve_actual_open" => false
      }
    }
  end

  # Accept only with a fresh physical observation under this grant.
  def refill(d, id, liters) do
    tank = d.entities[id]
    fields = tank["fields"]
    total = fields["fuel_liters"] + liters

    if d.grants[tank["group"]].seq > 0 and liters > 0 and total <= 100.0 and
         not fields["valve_actual_open"] and not fields["valve_requested_open"] do
      {:patch, %{"fuel_liters" => total}, "refilled"}
    else
      {d, "denied"}
    end
  end

  def close_valve(server),
    do: ActorSync.put_fields(server, "tank-1", %{"valve_actual_open" => false})
end
```

`Demo.with_tank/1` adds the type. `Demo.ensure_tank/1` creates the stationary tank only on its first start. `Demo.report/3` routes live requests to `Demo.Tank.refill/3`. An accepted patch goes through the host field checks and commits together with the event ID, result and revision. A retry returns the prior result without a second refill. Late reports enter manual review. The example policy uses the last accepted checkpoint and requires a closed valve with no pending open request. It cannot certify real equipment safety.

## Unreal application

The game owns these properties. The checked C++ names resolve only the local properties explicitly listed in Bindings.

```cpp
// FuelTank.h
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
```

```cpp
// FuelTank.cpp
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
```

Map `fuel_tank` version 1 to this class in project settings. Leave Persistent Id empty for dynamic spawning. Set it to `tank-1` on a placed instance. The component observes changes to explicitly bound properties at the configured checkpoint cadence. Gameplay updates IsValveOpen when the physical valve changes. It can disagree with WantsValveOpen, for example when jammed. No application tick or transport callback is required.

## Blueprint-only setup

1. Create an Actor Blueprint with a movable physics-capable primitive root and an Actor Sync component. Select type key `fuel_tank` and enable Request Physics.
2. Create the four properties from the table. Add exactly three Bindings rows with the listed wire field, owner property and writer. Leave the same-named local variable unbound. Register this Blueprint as the class for version 1 instead of the C++ class.
3. Bind the gauge to FuelRemaining. On the physical valve's own change event, set IsValveOpen. Add `request_refill` to Events. Connect the refill button to Report Event with that name. Make Actor Sync Arguments with one Numbers entry `liters` set to the requested amount. Leave Strings and Flags empty. An empty returned ID indicates a local failure. The gauge follows the host update. Do not assign the gauge directly.
4. Start Play to validate at binding time. Check the log for the type, field and failure reason. A missing or incompatible property also identifies the local target. Missing authority, duplicate fields or destinations, unknown properties, incompatible types and disagreement with the host schema block that binding before any property changes. Other valid types continue syncing.

## Authority and recovery

- Both peers validate the schema version, field names, value types and explicit writers. The client resolves only locally declared properties. The service enforces its own schema on every incoming patch. Reject the whole patch on any mixed or unauthorized field. Reject an old grant even if its sequence exceeds the new grant's sequence.
- The plugin applies the snapshot with reporting disabled. Applying incoming state sends no property change event. Each complete physical checkpoint includes the current delegated values even if unchanged. Host fields never enter outbound checkpoints. An ordinary host delta must leave locally simulated fields alone during a grant.
- Each accepted group checkpoint stores motion and granted field values atomically. Coalescing must retain the latest value of every granted field, including a change whose earlier packet never arrived. Include them in final releases. The host never infers an actual valve change from a request.
- On disconnect, stop reporting and discard queued physical updates. The server starts from the last accepted valve state, or the handoff value if no checkpoint arrived. Once it detects disconnection, Elixir can overwrite the actual state too. Never infer that a disconnected valve is safe for a consequential action. Let the host require fresh evidence or reconcile it.
- On restart, stage a fresh snapshot. Bind one tank by ID. Reapply the grant's effective state before enabling a new writer. Do not replay a stale local valve value. Durable events follow their separate outbox policy.

## Verification

Run `mix test --only bindings` for authority, schema and event replay checks and `python3 test/tank.py` for real TCP, command handling, refill, disconnect and process failure checks. The [Unreal runner](../LOCAL-UNREAL.md) adds reflected property checks, a vessel command, a 75 L to 85 L approved refill, a 60 L open-valve checkpoint and a forced restart with the host's 45 L closed-valve baseline.
