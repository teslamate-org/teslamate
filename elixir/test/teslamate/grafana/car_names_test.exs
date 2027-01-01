defmodule TeslaMate.Grafana.CarNamesTest do
  use TeslaMate.DataCase

  alias TeslaMate.{Log, Repo, Settings, Vehicles}

  test "dashboard selectors keep car IDs and distinguish aliases, Tesla names and VINs" do
    queries =
      for path <- Path.wildcard(Path.expand("../../../../grafana/dashboards/**/*.json", __DIR__)),
          %{"name" => "car_id"} = variable <-
            Jason.decode!(File.read!(path))["templating"]["list"] do
        assert variable["definition"] == variable["query"], path
        variable["query"]
      end

    assert [query] = Enum.uniq(queries)

    {:ok, a} =
      Log.create_car(%{eid: 1, vid: 1, vin: "VIN123456", name: "Model 3", display_priority: 1})

    {:ok, b} = Log.create_car(%{eid: 2, vid: 2, vin: "VIN654321", display_priority: 2})
    labels = fn -> Repo.query!(query).rows end
    assert labels.() == [[a.id, "Model 3"], [b.id, "VIN VIN654321"]]

    {:ok, _} =
      Settings.update_car_settings(Settings.get_car_settings!(b), %{use_local_name: true})

    {:ok, _} = Settings.update_local_name(b, %{local_name: "Model 3"})
    assert labels.() == [[a.id, "Model 3 - 123456"], [b.id, "Model 3 - 654321"]]

    {:ok, _} = Settings.update_local_name(b, %{local_name: "Táta"})

    Vehicles.create_or_update!(%TeslaApi.Vehicle{
      id: 2,
      vehicle_id: 2,
      vin: b.vin,
      display_name: "New"
    })

    assert labels.() == [[a.id, "Model 3"], [b.id, "Táta"]]

    {:ok, _} =
      Settings.update_car_settings(Settings.get_car_settings!(b), %{use_local_name: false})

    assert labels.() == [[a.id, "Model 3"], [b.id, "New"]]
  end
end
