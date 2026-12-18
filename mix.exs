defmodule PalmSync4Mac.MixProject do
  use Mix.Project

  def project do
    [
      app: :palm_sync_4_mac,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      compilers: [:unifex, :bundlex] ++ Mix.compilers(),
      deps: deps(),
      elixirc_paths: elixirc_paths(Mix.env()),

      # Docs
      name: "PalmSync4Mac",
      source_url: "https://github.com/mrmarbury/PalmSync4Mac",
      homepage_url: "https://github.com/mrmarbury/PalmSync4Mac",
      docs: &docs/0
    ]
  end

  # The shared test fixtures (PalmSync4Mac.TestSupport) compile only in
  # the test environment; production and dev builds never see them.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :runtime_tools, :observer, :wx],
      mod: {PalmSync4Mac.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ash, "~> 3.37"},
      {:ash_sqlite, "~> 0.2.0"},
      {:jason, "~> 1.4"},
      {:unifex, "~> 1.2"},
      {:timex, "~> 3.7"},
      {:enum_type, "~> 1.1"},
      {:typedstruct, "~> 0.5", app: false},
      {:typed_struct_lens, "~> 0.1"},
      {:typed_struct_nimble_options, "~> 0.1"},
      {:codepagex, "~> 0.1.13"},
      # dev & test
      {:patch, "~> 0.15", only: [:test]},
      # ash wants it as prod dep so we can't restrict it to test only
      {:stream_data, "~> 1.0"},
      {:mox, "~> 1.2", only: [:test], runtime: false},
      {:ex_doc, "~> 0.38", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:igniter, "~> 0.6", only: [:dev, :test]}
    ]
  end

  defp docs do
    [
      # The main page in the docs
      main: "PalmSync4Mac",
      logo: "logo.png",
      extras: ["README.md"]
    ]
  end
end
