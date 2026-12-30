# Proposed field bindings for Actor Sync

Review draft for [#7](https://github.com/plattegruber/actor-sync/issues/7). The field API is experimental. The server and TCP test exercise the handoff below. The new Unreal code still needs engine validation. The refill event and removal of the legacy vessel API remain proposals.

Read the working examples together.

- [Elixir tank schema and creation](../examples/tank.exs) and [host registration and edits](../test/driver.exs)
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

## Elixir application

The following extended proposal adds a refill request to the working tank example. A list preserves duplicate declarations for validation. Each entry names the field, value type and authority.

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

  # Call only on first creation. Subsequent loads read the stored row.
  def new(motion) do
    %{
      "entity_id" => "tank-1", "type" => "fuel_tank", "schema" => 1,
      "binding" => "spawn_if_missing", "group" => "valve-1", "rev" => 0,
      "motion" => motion,
      "fields" => %{
        "fuel_liters" => 80.0,
        "valve_requested_open" => false,
        "valve_actual_open" => false
      }
    }
  end

  def request_open(server, id) do
    ActorSync.put_fields(server, id, %{"valve_requested_open" => true})
  end

  # Pure policy evaluated in the host transaction for request_refill.
  def refill(tank, liters) do
    fields = tank["fields"]
    total = fields["fuel_liters"] + liters
    if liters > 0 and total <= 100.0 and not fields["valve_actual_open"] do
      {:accept, %{"fuel_liters" => total}, "refilled"}
    else
      {:reject, "denied"}
    end
  end
end
```

Register with `Map.put(types, "fuel_tank", Demo.Tank.schema())`. Supply a stationary rigid-body motion record and a non-overlapping starting position. Use the existing group grant for this physical example. Initial creation seeds all fields. While the connected runtime holds authority, even a full host put cannot change a delegated value. Use sparse puts for host changes so a fuel edit cannot overwrite a newer valve checkpoint.

In the proposed event extension the host routes only the declared `request_refill` event for a fuel tank to `Demo.Tank.refill/2`. Commit the validated host patch, revision, event key and result together before acknowledging. Requests grant no write permission and a repeated event ID cannot add fuel twice. A command remains an explicit request with receipt, deadline and outcome. No network-selected function calls.

## Unreal application

Declare properties on the Actor. Register bindings on the component using checked C++ property names. A missing writer is an error, including where the property and field have identical names.

```cpp
// FuelTank.h in the game module
#pragma once
#include "CoreMinimal.h"
#include "GameFramework/Actor.h"
#include "ActorSync.h"
#include "FuelTank.generated.h"

UCLASS()
class AFuelTank : public AActor
{
    GENERATED_BODY()
public:
    AFuelTank();
    UPROPERTY(VisibleAnywhere, BlueprintReadOnly, Category="Tank") TObjectPtr<UActorSyncComponent> Sync;
    UPROPERTY(BlueprintReadOnly, Category="Tank") double FuelRemaining = 0.;
    UPROPERTY(BlueprintReadOnly, Category="Tank") bool WantsValveOpen = false;
    UPROPERTY(BlueprintReadWrite, Category="Tank") bool IsValveOpen = true;
    UPROPERTY(BlueprintReadWrite, Category="Tank") double fuel_liters = -1.;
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
    Sync->Bindings = {
        {TEXT("fuel_liters"), GET_MEMBER_NAME_CHECKED(AFuelTank, FuelRemaining), EActorSyncWriter::Elixir},
        {TEXT("valve_requested_open"), GET_MEMBER_NAME_CHECKED(AFuelTank, WantsValveOpen), EActorSyncWriter::Elixir},
        {TEXT("valve_actual_open"), GET_MEMBER_NAME_CHECKED(AFuelTank, IsValveOpen), EActorSyncWriter::UnrealWhileGranted}
    };
}
```

Map `fuel_tank` version 1 to this class in project settings. Leave Persistent Id empty for dynamic spawning. Set it to `tank-1` on a placed instance. The component observes changes to explicitly bound properties at the configured checkpoint cadence. Gameplay updates IsValveOpen when the physical valve changes. It can disagree with WantsValveOpen, for example when jammed. No application tick or transport callback is required.

## Blueprint-only setup

1. Create an Actor Blueprint with a movable physics-capable primitive root and an Actor Sync component. Select type key `fuel_tank` and enable Request Physics.
2. Create the four properties from the table. Add exactly three Bindings rows with the listed wire field, owner property and writer. Leave the same-named local variable unbound. Register this Blueprint as the class for version 1 instead of the C++ class.
3. Bind the gauge to FuelRemaining. On the physical valve's own change event, set IsValveOpen. A refill button would need the proposed Request Refill event. Do not assign the gauge directly.
4. Start Play to validate at binding time. A binding error must name the type, field, property and reason. Missing authority, duplicate fields or destinations, unknown properties, incompatible types and disagreement with the host schema block that binding before any property changes. Other valid types continue syncing.

## Authority and recovery

- Both peers validate the schema version, field names, value types and explicit writers. The client resolves only locally declared properties. The service enforces its own schema on every incoming patch. Reject the whole patch on any mixed or unauthorized field. Reject an old grant even if its sequence exceeds the new grant's sequence.
- The plugin applies the snapshot with reporting disabled. Applying incoming state sends no property change event. Each complete physical checkpoint includes the current delegated values even if unchanged. Host fields never enter outbound checkpoints. An ordinary host delta must leave locally simulated fields alone during a grant.
- Each accepted group checkpoint stores motion and granted field values atomically. Coalescing must retain the latest value of every granted field, including a change whose earlier packet never arrived. Include them in final releases. The host never infers an actual valve change from a request.
- On disconnect, stop reporting and discard queued physical updates. The server starts from the last accepted valve state, or the handoff value if no checkpoint arrived. Once it detects disconnection, Elixir can overwrite the actual state too. Never infer that a disconnected valve is safe for a consequential action. Let the host require fresh evidence or reconcile it.
- On restart, stage a fresh snapshot. Bind one tank by ID. Reapply the grant's effective state before enabling a new writer. Do not replay a stale local valve value. Durable events follow their separate outbox policy.

## Review and acceptance

Start at 80 L. Publish 60 L from the host and verify the gauge reads 60 while local fuel_liters stays -1. Request opening, leave the physical valve shut, then open it under a grant. Observe exactly one transition on the host and no echo. Reject a client patch containing fuel and a host patch changing actual state. Kill Unreal, let the lease expire and publish 45 L. Restart with a conflicting local default. Require one tank at 45 L, the last accepted valve state and a fresh token. Reject the delayed old update and accept the next actual valve transition from the new owner.

Pending API review, move vessel bindings, demo hull, camera, command and event wrappers to the Probe project. The present build preserves these for compatibility. Retain vessel recovery tests alongside the tank. Require an explicit capability or protocol upgrade before accepting granted fields. Existing v1 peers cannot safely infer ownership. Keep migration, persistence upgrades and Blueprint compatibility under review until both peers pass these checks.
