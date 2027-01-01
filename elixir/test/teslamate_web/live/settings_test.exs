defmodule TeslaMateWeb.SettingsLiveTest do
  use TeslaMateWeb.ConnCase

  alias TeslaMate.{Settings, Locations, Repo}

  import TestHelper, only: [decimal: 1]

  describe "units" do
    test "unit of length: shows 'km' by default", %{conn: conn} do
      assert {:ok, view, html} = live(conn, "/settings")

      assert [
               {"select", _,
                [
                  {"option", [{"selected", ""}, {"value", "km"}], ["km"]},
                  {"option", [{"value", "mi"}], ["mi"]}
                ]}
             ] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_unit_of_length")

      assert [
               {"select", _,
                [
                  {"option", [{"value", "km"}], ["km"]},
                  {"option", [{"selected", ""}, {"value", "mi"}], ["mi"]}
                ]}
             ] =
               render_change(view, :change, %{global_settings: %{unit_of_length: :mi}})
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_unit_of_length")

      assert settings = Settings.get_global_settings!()
      assert settings.unit_of_length == :mi
    end

    test "unit of temperature: shows '°C' by default", %{conn: conn} do
      assert {:ok, view, html} = live(conn, "/settings")

      assert [
               {"select", _,
                [
                  {"option", [{"selected", ""}, {"value", "C"}], ["°C"]},
                  {"option", [{"value", "F"}], ["°F"]}
                ]}
             ] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_unit_of_temperature")

      assert [
               {"select", _,
                [
                  {"option", [{"value", "C"}], ["°C"]},
                  {"option", [{"selected", ""}, {"value", "F"}], ["°F"]}
                ]}
             ] =
               render_change(view, :change, %{global_settings: %{unit_of_temperature: :F}})
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_unit_of_temperature")

      assert settings = Settings.get_global_settings!()
      assert settings.unit_of_temperature == :F
    end

    test "unit of pressure: shows 'bar' by default", %{conn: conn} do
      assert {:ok, view, html} = live(conn, "/settings")

      assert [
               {"select", _,
                [
                  {"option", [{"selected", ""}, {"value", "bar"}], ["bar"]},
                  {"option", [{"value", "psi"}], ["psi"]}
                ]}
             ] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_unit_of_pressure")

      assert [
               {"select", _,
                [
                  {"option", [{"value", "bar"}], ["bar"]},
                  {"option", [{"selected", ""}, {"value", "psi"}], ["psi"]}
                ]}
             ] =
               render_change(view, :change, %{global_settings: %{unit_of_pressure: :psi}})
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_unit_of_pressure")

      assert settings = Settings.get_global_settings!()
      assert settings.unit_of_pressure == :psi
    end
  end

  describe "global settings" do
    test "shows :rated by default", %{conn: conn} do
      assert {:ok, _view, html} = live(conn, "/settings")

      assert [
               {"select", _,
                [
                  {"option", [{"value", "ideal"}], ["ideal"]},
                  {"option", [{"selected", ""}, {"value", "rated"}], ["rated"]}
                ]}
             ] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_preferred_range")
    end

    test "changes base_url", %{conn: conn} do
      assert {:ok, view, _html} = live(conn, "/settings")

      assert render_change(view, :change, %{global_settings: %{base_url: nil}})
             |> Floki.parse_document!()
             |> Floki.find("#global_settings_base_url")
             |> Floki.attribute("value") == []

      assert Settings.get_global_settings!().base_url == nil

      assert render_change(view, :change, %{
               global_settings: %{base_url: " https://example.com/  "}
             })
             |> Floki.parse_document!()
             |> Floki.find("#global_settings_base_url")
             |> Floki.attribute("value") == ["https://example.com"]

      assert Settings.get_global_settings!().base_url == "https://example.com"
    end

    test "changes grafana_url", %{conn: conn} do
      assert {:ok, view, _html} = live(conn, "/settings")

      assert render_change(view, :change, %{global_settings: %{grafana_url: nil}})
             |> Floki.parse_document!()
             |> Floki.find("#global_settings_grafana_url")
             |> Floki.attribute("value") == []

      assert Settings.get_global_settings!().grafana_url == nil

      assert render_change(view, :change, %{
               global_settings: %{grafana_url: " https://example.com/  "}
             })
             |> Floki.parse_document!()
             |> Floki.find("#global_settings_grafana_url")
             |> Floki.attribute("value") == ["https://example.com"]

      assert Settings.get_global_settings!().grafana_url == "https://example.com"
    end
  end

  describe "language" do
    alias Locations.Address

    test "changes language", %{conn: conn} do
      {:ok, %Address{id: address_id}} =
        Locations.create_address(%{
          display_name: "foo",
          name: "bar",
          latitude: 0,
          longitude: 0,
          osm_id: 0,
          osm_type: "way",
          raw: %{}
        })

      assert {:ok, view, html} = live(conn, "/settings")

      assert [{"option", [{"selected", ""}, {"value", "en"}], ["English"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_language option[selected]")

      render_change(view, :change, %{global_settings: %{language: "de"}})

      assert [{"option", [{"selected", ""}, {"value", "de"}], ["German"]}] =
               render_async(view)
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_language option[selected]")

      assert %Address{country: "de"} = Repo.get(Address, address_id)
    end

    test "keeps other settings changed while the language changes", %{conn: conn} do
      # holds the language change back until the other change is saved
      test = self()

      running =
        Task.async(fn ->
          TeslaMate.Mutex.run(Settings.language_change_mutex(), fn ->
            send(test, :running)
            receive do: (:done -> :ok)
          end)
        end)

      assert_receive :running

      assert {:ok, view, _html} = live(conn, "/settings")

      render_change(view, :change, %{global_settings: %{language: "de"}})
      render_change(view, :change, %{global_settings: %{unit_of_length: "mi"}})

      send(running.pid, :done)
      assert :ok = Task.await(running)

      html = render_async(view)

      assert [{"option", [{"selected", ""}, {"value", "de"}], ["German"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_language option[selected]")

      assert [{"option", [{"selected", ""}, {"value", "mi"}], ["mi"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_unit_of_length option[selected]")

      assert %Settings.GlobalSettings{language: "de", unit_of_length: :mi} =
               Settings.get_global_settings!()
    end

    test "changes other settings without refreshing the addresses", %{conn: conn} do
      {:ok, %Address{id: address_id}} =
        Locations.create_address(%{
          display_name: "foo",
          name: "bar",
          latitude: 0,
          longitude: 0,
          osm_id: 0,
          osm_type: "way",
          raw: %{}
        })

      assert {:ok, view, _html} = live(conn, "/settings")

      # the form sends the unchanged language along
      html =
        render_change(view, :change, %{global_settings: %{language: "en", unit_of_length: "mi"}})

      assert [] = html |> Floki.parse_document!() |> Floki.find(".select.is-loading")
      assert %Settings.GlobalSettings{unit_of_length: :mi} = Settings.get_global_settings!()
      assert %Address{country: nil} = Repo.get(Address, address_id)
    end

    @tag :capture_log
    test "shows error", %{conn: conn} do
      {:ok, %Address{id: address_id}} =
        Locations.create_address(%{
          display_name: "error",
          name: "bar",
          latitude: 0,
          longitude: 0,
          osm_id: 0,
          osm_type: "way",
          raw: %{}
        })

      assert {:ok, view, html} = live(conn, "/settings")

      assert [{"option", [{"selected", ""}, {"value", "en"}], ["English"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_language option[selected]")

      render_change(view, :change, %{global_settings: %{language: "de"}})

      html = render_async(view)

      assert "There was a problem retrieving data from OpenStreetMap. Please try again later." =
               html
               |> Floki.parse_document!()
               |> Floki.find("form .field-body")
               |> Floki.find("p.help")
               |> Floki.text()

      assert [{"option", [{"selected", ""}, {"value", "en"}], ["English"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_language option[selected]")

      assert %Address{
               display_name: "error",
               name: "bar",
               latitude: decimal("0.000000"),
               longitude: decimal("0.000000"),
               osm_id: 0,
               osm_type: "way",
               raw: %{}
             } = Repo.get(Address, address_id)
    end

    @tag :capture_log
    test "clears the error when the language changes again", %{conn: conn} do
      {:ok, %Address{id: address_id} = address} =
        Locations.create_address(%{
          display_name: "error",
          name: "bar",
          latitude: 0,
          longitude: 0,
          osm_id: 0,
          osm_type: "way",
          raw: %{}
        })

      assert {:ok, view, _html} = live(conn, "/settings")

      render_change(view, :change, %{global_settings: %{language: "de"}})

      assert "There was a problem retrieving data from OpenStreetMap. Please try again later." =
               view |> render_async() |> refresh_error()

      # OpenStreetMap answers again
      {:ok, _} = Locations.update_address(address, %{display_name: "foo"})

      render_change(view, :change, %{global_settings: %{language: "de"}})
      html = render_async(view)

      assert "" = refresh_error(html)

      assert [{"option", [{"selected", ""}, {"value", "de"}], ["German"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_language option[selected]")

      assert %Settings.GlobalSettings{language: "de"} = Settings.get_global_settings!()
      assert %Address{country: "de"} = Repo.get(Address, address_id)
    end

    @tag :capture_log
    test "keeps the error when other settings change", %{conn: conn} do
      {:ok, %Address{}} =
        Locations.create_address(%{
          display_name: "error",
          name: "bar",
          latitude: 0,
          longitude: 0,
          osm_id: 0,
          osm_type: "way",
          raw: %{}
        })

      assert {:ok, view, _html} = live(conn, "/settings")

      render_change(view, :change, %{global_settings: %{language: "de"}})
      render_async(view)

      html =
        render_change(view, :change, %{global_settings: %{language: "en", unit_of_length: "mi"}})

      assert "There was a problem retrieving data from OpenStreetMap. Please try again later." =
               refresh_error(html)

      assert %Settings.GlobalSettings{language: "en", unit_of_length: :mi} =
               Settings.get_global_settings!()
    end

    defp refresh_error(html) do
      html
      |> Floki.parse_document!()
      |> Floki.find("form .field-body")
      |> Floki.find("p.help")
      |> Floki.text()
    end

    @tag :capture_log
    test "shows an error if changing the language crashes", %{conn: conn} do
      {:ok, %Address{id: address_id} = address} =
        Locations.create_address(%{
          display_name: "crash",
          name: "bar",
          latitude: 0,
          longitude: 0,
          osm_id: 0,
          osm_type: "way",
          raw: %{}
        })

      assert {:ok, view, _html} = live(conn, "/settings")

      render_change(view, :change, %{global_settings: %{language: "de"}})

      html = render_async(view)

      assert "An error occurred" =
               html
               |> Floki.parse_document!()
               |> Floki.find("form .field-body")
               |> Floki.find("p.help")
               |> Floki.text()

      assert [{"option", [{"selected", ""}, {"value", "en"}], ["English"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_language option[selected]")

      assert [] = html |> Floki.parse_document!() |> Floki.find(".select.is-loading")

      assert %Settings.GlobalSettings{language: "en"} = Settings.get_global_settings!()
      assert Repo.get(Address, address_id).country == address.country
    end

    test "adds a query param when changing the UI language", %{conn: conn} do
      assert {:ok, view, html} = live(conn, "/settings")

      assert [{"option", [{"selected", ""}, {"value", "en"}], ["English"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_ui option[selected]")

      render_change(view, :change, %{global_settings: %{ui: "de"}})
      assert_redirect(view, path = "/settings?locale=de")

      assert {:ok, _view, html} = live(conn, path)

      assert [{"option", [{"selected", ""}, {"value", "de"}], ["German"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#global_settings_ui option[selected]")

      assert html =~ "Einstellungen"
    end
  end

  describe "car settings" do
    alias TeslaMate.{Log, Settings}

    defp car_fixture(attrs) do
      attrs =
        Enum.into(attrs, %{
          efficiency: 0.153,
          eid: 42,
          model: "S",
          vid: 42,
          name: "foo",
          trim_badging: "P100D",
          vin: "12345F",
          settings: %{}
        })

      {:ok, car} = Log.create_car(attrs)

      {:ok, _} =
        car
        |> Settings.get_car_settings!()
        |> Settings.update_car_settings(attrs.settings)

      car
    end

    test "toggles the local name only for the selected car in tabs and order", %{conn: conn} do
      car = car_fixture(name: nil, settings: %{use_local_name: true})
      other = car_fixture(name: "Model 3", eid: 2, vid: 2, vin: "2")
      {:ok, _} = Settings.update_local_name(car, %{local_name: "Moje"})
      {:ok, view, _} = live(conn, "/settings?car=#{car.id}")
      toggle = "#car_settings_#{car.id}_use_local_name"
      assert has_element?(view, "#{toggle}[checked]")
      assert has_element?(view, ".tabs li.is-active", "Moje")
      assert has_element?(view, ".car-order-row .label", "Moje")

      render_change(view, :change, %{"car_settings_#{car.id}" => %{use_local_name: false}})
      refute has_element?(view, "#{toggle}[checked]")
      assert has_element?(view, ".tabs li.is-active", "VIN #{car.vin}")
      assert has_element?(view, ".car-order-row .label", "VIN #{car.vin}")
      assert has_element?(view, ".tabs li", "Model 3")
      refute Settings.get_car_settings!(other).use_local_name
    end

    test "shows the order list and tabs in display order", %{conn: conn} do
      _first = car_fixture(%{name: "first", eid: 1, vid: 1, vin: "1", display_priority: 2})
      _second = car_fixture(%{name: "second", eid: 2, vid: 2, vin: "2", display_priority: 1})

      assert {:ok, _view, html} = live(conn, "/settings")
      html = Floki.parse_document!(html)

      assert Floki.find(html, ".tabs li") |> Enum.map(&Floki.text/1) == ["second", "first"]

      assert Floki.find(html, ".car-order-row .label") |> Enum.map(&Floki.text/1) ==
               ["second", "first"]
    end

    test "shows unnamed cars by their VIN, like the car summary", %{conn: conn} do
      _unnamed =
        car_fixture(%{name: nil, eid: 1, vid: 1, vin: "5YJ3E1EA1KF000001", display_priority: 1})

      _named = car_fixture(%{name: "named", eid: 2, vid: 2, vin: "2", display_priority: 2})

      assert {:ok, _view, html} = live(conn, "/settings")
      html = Floki.parse_document!(html)

      assert Floki.find(html, ".tabs li") |> Enum.map(&Floki.text/1) ==
               ["VIN 5YJ3E1EA1KF000001", "named"]

      assert Floki.find(html, ".car-order-row .label") |> Enum.map(&Floki.text/1) ==
               ["VIN 5YJ3E1EA1KF000001", "named"]
    end

    test "moving a car that is not the selected tab reorders the list and tabs and persists priorities",
         %{conn: conn} do
      first = car_fixture(%{name: "first", eid: 1, vid: 1, vin: "1", display_priority: 2})
      second = car_fixture(%{name: "second", eid: 2, vid: 2, vin: "2", display_priority: 1})

      assert {:ok, view, html} = live(conn, "/settings?car=#{first.id}")
      html = Floki.parse_document!(html)

      assert Floki.find(html, ".tabs .is-active") |> Floki.text() == "first"

      assert Floki.find(html, ".car-order-row .label") |> Enum.map(&Floki.text/1) ==
               ["second", "first"]

      html =
        view
        |> render_click("move_car", %{"id" => to_string(second.id), "direction" => "down"})
        |> Floki.parse_document!()

      assert Floki.find(html, ".tabs li") |> Enum.map(&Floki.text/1) == ["first", "second"]

      assert Floki.find(html, ".car-order-row .label") |> Enum.map(&Floki.text/1) ==
               ["first", "second"]

      # the selected tab does not change just because another car moved
      assert Floki.find(html, ".tabs .is-active") |> Floki.text() == "first"

      assert Repo.get!(TeslaMate.Log.Car, first.id).display_priority == 1
      assert Repo.get!(TeslaMate.Log.Car, second.id).display_priority == 2
    end

    test "disables move up on the first row and move down on the last row", %{conn: conn} do
      first = car_fixture(%{name: "first", eid: 1, vid: 1, vin: "1", display_priority: 1})
      last = car_fixture(%{name: "last", eid: 2, vid: 2, vin: "2", display_priority: 2})

      assert {:ok, _view, html} = live(conn, "/settings")
      html = Floki.parse_document!(html)

      assert Floki.attribute(Floki.find(html, "#move-car-#{first.id}-up"), "disabled") == [""]
      assert Floki.attribute(Floki.find(html, "#move-car-#{first.id}-down"), "disabled") == []
      assert Floki.attribute(Floki.find(html, "#move-car-#{last.id}-up"), "disabled") == []
      assert Floki.attribute(Floki.find(html, "#move-car-#{last.id}-down"), "disabled") == [""]
    end

    test "hides the order list with one car", %{conn: conn} do
      car_fixture(%{name: "only", eid: 1, vid: 1, vin: "1"})
      assert {:ok, _view, html} = live(conn, "/settings")
      html = Floki.parse_document!(html)
      assert Floki.find(html, ".car-order-row") == []
    end

    test "hides most of the sleep mode settings if streaming is enabled", %{conn: conn} do
      car = car_fixture(settings: %{use_streaming_api: true})

      assert {:ok, _view, html} = live(conn, "/settings")
      html = Floki.parse_document!(html)

      assert [] = Floki.find(html, "#car_settings_#{car.id}_suspend_min")
      assert [] = Floki.find(html, "#car_settings_#{car.id}_suspend_after_idle_min")

      assert [] =
               html
               |> Floki.find("#car_settings_#{car.id}_req_not_unlocked")
               |> Floki.attribute("checked")
    end

    test "shows 21 and 15 minutes by default if streaming is disabled", %{conn: conn} do
      car = car_fixture(settings: %{use_streaming_api: false})

      assert {:ok, _view, html} = live(conn, "/settings")
      html = Floki.parse_document!(html)

      assert [
               {"option", [{"value", "12"}], ["12 min"]},
               {"option", [{"value", "15"}], ["15 min"]},
               {"option", [{"value", "18"}], ["18 min"]},
               {"option", [{"selected", ""}, {"value", "21"}], ["21 min"]},
               {"option", [{"value", "24"}], ["24 min"]},
               {"option", [{"value", "27"}], ["27 min"]},
               {"option", [{"value", "30"}], ["30 min"]},
               {"option", [{"value", "35"}], ["35 min"]},
               {"option", [{"value", "40"}], ["40 min"]},
               {"option", [{"value", "45"}], ["45 min"]},
               {"option", [{"value", "50"}], ["50 min"]},
               {"option", [{"value", "55"}], ["55 min"]},
               {"option", [{"value", "60"}], ["60 min"]},
               {"option", [{"value", "65"}], ["65 min"]},
               {"option", [{"value", "70"}], ["70 min"]},
               {"option", [{"value", "75"}], ["75 min"]},
               {"option", [{"value", "80"}], ["80 min"]},
               {"option", [{"value", "85"}], ["85 min"]},
               {"option", [{"value", "90"}], ["90 min"]}
             ] = Floki.find(html, "#car_settings_#{car.id}_suspend_min option")

      assert [
               {"option", [{"value", "3"}], ["3 min"]},
               {"option", [{"value", "5"}], ["5 min"]},
               {"option", [{"value", "10"}], ["10 min"]},
               {"option", [{"selected", ""}, {"value", "15"}], ["15 min"]},
               {"option", [{"value", "20"}], ["20 min"]},
               {"option", [{"value", "25"}], ["25 min"]},
               {"option", [{"value", "30"}], ["30 min"]},
               {"option", [{"value", "35"}], ["35 min"]},
               {"option", [{"value", "40"}], ["40 min"]},
               {"option", [{"value", "45"}], ["45 min"]},
               {"option", [{"value", "50"}], ["50 min"]},
               {"option", [{"value", "55"}], ["55 min"]},
               {"option", [{"value", "60"}], ["60 min"]}
             ] = Floki.find(html, "#car_settings_#{car.id}_suspend_after_idle_min option")
    end

    test "By default, the vehicle must be locked to fall asleep", %{conn: conn} do
      car = car_fixture(settings: %{req_not_unlocked: true})

      assert {:ok, _view, html} = live(conn, "/settings")
      html = Floki.parse_document!(html)

      assert [""] =
               html
               |> Floki.find("#car_settings_#{car.id}_req_not_unlocked")
               |> Floki.attribute("checked")
    end

    test "reacts to change events", %{conn: conn} do
      car =
        car_fixture(
          settings: %{
            suspend_min: 21,
            suspend_after_idle_min: 15,
            req_not_unlocked: true,
            free_supercharging: false,
            use_streaming_api: false
          }
        )

      assert {:ok, view, _html} = live(conn, "/settings")

      assert [{"option", [{"selected", ""}, {"value", "90"}], ["90 min"]}] =
               render_change(view, :change, %{
                 "car_settings_#{car.id}" => %{suspend_min: 90, use_streaming_api: false}
               })
               |> Floki.parse_document!()
               |> Floki.find("#car_settings_#{car.id}_suspend_min option[selected]")

      assert [settings] = Settings.get_car_settings()
      assert settings.suspend_min == 90

      assert [{"option", [{"selected", ""}, {"value", "30"}], ["30 min"]}] =
               render_change(view, :change, %{
                 "car_settings_#{car.id}" => %{
                   suspend_after_idle_min: 30,
                   use_streaming_api: false
                 }
               })
               |> Floki.parse_document!()
               |> Floki.find("#car_settings_#{car.id}_suspend_after_idle_min option[selected]")

      assert [settings] = Settings.get_car_settings()
      assert settings.suspend_after_idle_min == 30

      html =
        render_change(view, :change, %{"car_settings_#{car.id}" => %{req_not_unlocked: false}})
        |> Floki.parse_document!()

      assert [] =
               html
               |> Floki.find("#car_settings_#{car.id}_req_not_unlocked")
               |> Floki.attribute("checked")

      assert [settings] = Settings.get_car_settings()
      assert settings.req_not_unlocked == false

      ## Charge cost

      assert [] ==
               html
               |> Floki.find("#car_settings_#{car.id}_free_supercharging")
               |> Floki.attribute("checked")

      html =
        render_change(view, :change, %{"car_settings_#{car.id}" => %{free_supercharging: true}})
        |> Floki.parse_document!()

      assert [""] ==
               html
               |> Floki.find("#car_settings_#{car.id}_free_supercharging")
               |> Floki.attribute("checked")

      assert [settings] = Settings.get_car_settings()
      assert settings.free_supercharging == true

      ## Streaming API

      assert [] ==
               html
               |> Floki.find("#car_settings_#{car.id}_use_streaming_api")
               |> Floki.attribute("checked")

      assert [""] ==
               render_change(view, :change, %{
                 "car_settings_#{car.id}" => %{use_streaming_api: true}
               })
               |> Floki.parse_document!()
               |> Floki.find("#car_settings_#{car.id}_use_streaming_api")
               |> Floki.attribute("checked")

      assert [settings] = Settings.get_car_settings()
      assert settings.use_streaming_api == true
    end

    test "stores the usable capacity when new per car", %{conn: conn} do
      car = car_fixture(settings: %{})

      assert {:ok, view, _html} = live(conn, "/settings")

      assert ["75.56"] =
               render_change(view, :change, %{
                 "car_settings_#{car.id}" => %{usable_kwh_new: "75.555"}
               })
               |> Floki.parse_document!()
               |> Floki.find("#car_settings_#{car.id}_usable_kwh_new")
               |> Floki.attribute("value")

      assert [settings] = Settings.get_car_settings()
      assert settings.usable_kwh_new == decimal("75.56")

      for {kwh, error} <- [
            {"-1", "must be greater than 0"},
            {"0.001", "must be greater than 0"},
            {"999.995", "must be less than 1000"}
          ] do
        html =
          render_change(view, :change, %{"car_settings_#{car.id}" => %{usable_kwh_new: kwh}})
          |> Floki.parse_document!()

        assert html |> Floki.find(".help.is-danger") |> Floki.text() =~ error
      end

      assert [settings] = Settings.get_car_settings()
      assert settings.usable_kwh_new == decimal("75.56")

      render_change(view, :change, %{"car_settings_#{car.id}" => %{usable_kwh_new: ""}})

      assert [settings] = Settings.get_car_settings()
      assert settings.usable_kwh_new == nil
    end

    test "changes between cars", %{conn: conn} do
      one = car_fixture(id: 10001, name: "one", eid: 10001, vid: 1001, vin: "10001")
      two = car_fixture(id: 10002, name: "two", eid: 10002, vid: 1002, vin: "10002")

      assert {:ok, view, html} = live(conn, "/settings")

      assert one.name ==
               html
               |> Floki.parse_document!()
               |> Floki.find(".tabs .is-active")
               |> Floki.text()

      # change settings of car "one"

      assert [{"option", [{"selected", ""}, {"value", "90"}], ["90 min"]}] =
               render_change(view, :change, %{
                 "car_settings_#{one.id}" => %{suspend_min: 90, use_streaming_api: false}
               })
               |> Floki.parse_document!()
               |> Floki.find("#car_settings_#{one.id}_suspend_min option[selected]")

      assert [settings, _] = Settings.get_car_settings()
      assert settings.suspend_min == 90

      # change car
      view
      |> element(".tabs li a", two.name)
      |> render_click()

      assert_redirect(view, path = "/settings?car=#{two.id}")
      assert {:ok, view, html} = live(conn, path)

      assert two.name ==
               html
               |> Floki.parse_document!()
               |> Floki.find(".tabs .is-active")
               |> Floki.text()

      assert [] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#car_settings_#{one.id}_suspend_min option[selected]")

      # change settings of car "two"

      assert [{"option", [{"selected", ""}, {"value", "60"}], ["60 min"]}] =
               render_change(view, :change, %{
                 "car_settings_#{two.id}" => %{suspend_min: 60, use_streaming_api: false}
               })
               |> Floki.parse_document!()
               |> Floki.find("#car_settings_#{two.id}_suspend_min option[selected]")

      # change back

      view
      |> element(".tabs li a", one.name)
      |> render_click()

      assert_redirect(view, path = "/settings?car=#{one.id}")
      assert {:ok, _view, html} = live(conn, path)

      assert one.name ==
               html
               |> Floki.parse_document!()
               |> Floki.find(".tabs .is-active")
               |> Floki.text()

      assert [{"option", [{"selected", ""}, {"value", "90"}], ["90 min"]}] =
               html
               |> Floki.parse_document!()
               |> Floki.find("#car_settings_#{one.id}_suspend_min option[selected]")
    end
  end

  describe "updates" do
    alias TeslaMate.Updater

    import Mock

    def github_mock do
      release = %{"tag_name" => "v1.1.3", "prerelease" => false, "draft" => false}
      resp = %Tesla.Env{status: 200, body: release}
      {Tesla.Adapter.Finch, [], call: fn _, _ -> {:ok, resp} end}
    end

    test "informs if an update is available", %{conn: conn} do
      with_mocks [github_mock()] do
        pid = start_supervised!({Updater, version: "1.0.0", check_after: 0})

        # start_supervised! returns once init/1 has; the check then runs in
        # handle_continue, and the Updater handles no message before it is
        # done. So this reply means the check has finished. The page asks
        # with a timeout of only 50 ms and shows no update otherwise.
        :sys.get_state(pid)

        assert {:ok, _view, html} = live(conn, "/settings")
        html = Floki.parse_document!(html)

        assert "#{TeslaMate.Version.describe()} (Update available: 1.1.3)" ==
                 html
                 |> Floki.find(".about tr:first-child td")
                 |> Floki.text()
                 |> String.trim()

        assert [
                 {"a",
                  [_, {"href", "https://github.com/teslamate-org/teslamate/releases"}, _, _, _],
                  [_, {_, _, ["Update available: 1.1.3"]}]}
               ] = Floki.find(html, ".footer a.button")
      end
    end
  end

  describe "vehicle reload" do
    import TeslaMate.VehicleCase, only: [online_event: 1]
    import Mock

    alias TeslaMate.{Api, Vehicles}
    alias TeslaMate.Log.Car

    @first %TeslaApi.Vehicle{display_name: "first", id: 1001, vehicle_id: 2001, vin: "VIN1"}
    @second %TeslaApi.Vehicle{display_name: "second", id: 1002, vehicle_id: 2002, vin: "VIN2"}

    setup do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      {:ok, _pid} =
        start_supervised(
          {ApiMock, name: :api_vehicle, events: [{:ok, online_event(now_ts)}], pid: self()}
        )

      {:ok, _pid} = start_supervised({Vehicles, vehicle: VehicleMock, vehicles: [@first]})
      assert_receive {ApiMock, {:stream, 2001, _}}

      :ok
    end

    test "starts the logger for a second car while the first keeps running", %{conn: conn} do
      [%{car: %Car{id: first_id}}] = Vehicles.list()
      first_pid = Process.whereis(:"#{first_id}")

      with_mock Api, [:passthrough],
        signed_in?: fn -> true end,
        list_vehicles: fn -> {:ok, [@first, @second]} end do
        assert {:ok, view, html} = live(conn, "/settings")
        refute html =~ "Car Order"

        view |> element("#reload-vehicles") |> render_click()
        html = render_async(view)

        assert html =~ "Started logging for: second"
        assert html =~ "Car Order"
        assert Process.whereis(:"#{first_id}") == first_pid
        assert [%{car: %Car{vin: "VIN1"}}, %{car: %Car{vin: "VIN2"}}] = Vehicles.list()
        assert_called_exactly(Api.list_vehicles(), 1)
      end
    end

    test "reports when no new vehicle was found", %{conn: conn} do
      with_mock Api, [:passthrough],
        signed_in?: fn -> true end,
        list_vehicles: fn -> {:ok, [@first]} end do
        assert {:ok, view, _html} = live(conn, "/settings")

        view |> element("#reload-vehicles") |> render_click()

        assert render_async(view) =~ "No new vehicle was found"
        assert has_element?(view, "#reload-vehicles:not([disabled])")
      end
    end

    test "is not offered while signed out", %{conn: conn} do
      assert {:ok, _view, html} = live(conn, "/settings")
      refute html =~ "reload-vehicles"
    end
  end

  describe "sign-out" do
    import Mock

    test "tba", %{conn: conn} do
      with_mocks [{TeslaMate.Api, [], signed_in?: fn -> true end, sign_out: fn -> :ok end}] do
        assert {:ok, view, _html} = live(conn, "/settings")

        view
        |> element("button", "Sign out")
        |> render_click()

        assert_redirect(view, "/")

        assert_called(TeslaMate.Api.sign_out())
      end
    end
  end
end
