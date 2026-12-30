defmodule DemoWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use DemoWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"

  slot :inner_block, required: true

  attr :active, :atom, default: nil

  def app(assigns) do
    ~H"""
    <.site_nav active={@active} />
    <main>
      {render_slot(@inner_block)}
    </main>
    <.site_footer />
    <.flash_group flash={@flash} />
    """
  end

  attr :active, :atom, default: nil

  def site_nav(assigns) do
    ~H"""
    <header class="sticky top-0 z-30 backdrop-blur-md bg-base-100/70 border-b border-base-300/60">
      <div class="mx-auto max-w-7xl px-4 sm:px-6 lg:px-8 h-16 flex items-center gap-3 sm:gap-6">
        <a href="/" class="flex items-center gap-2.5 group">
          <.lua_mark class="h-8 w-8" />
          <span class="font-semibold tracking-tight text-lg">
            Lua<span class="text-primary">.ex</span>
          </span>
        </a>

        <nav class="hidden lg:flex items-center gap-0 xl:gap-1 ml-0 xl:ml-4">
          <.nav_link href="/playground" active={@active == :playground}>Playground</.nav_link>
          <.nav_link href="/memory" active={@active == :memory}>Memory</.nav_link>
          <.nav_link href="/tour" active={@active == :tour}>Tour</.nav_link>
          <.nav_link href="/reference/opcodes" active={@active == :opcodes}>Opcodes</.nav_link>
          <.nav_link href="/reference/stdlib" active={@active == :stdlib}>Stdlib</.nav_link>
          <.nav_link href="/benchmarks" active={@active == :benchmarks}>Benchmarks</.nav_link>
          <.nav_link href="/about" active={@active == :about}>About</.nav_link>
          <a
            href="https://hexdocs.pm/lua"
            target="_blank"
            class="btn btn-ghost btn-sm font-medium"
          >
            Docs
          </a>
        </nav>

        <div class="flex-1" />

        <a
          href="https://github.com/deviceio/lua"
          target="_blank"
          class="btn btn-ghost btn-sm font-medium hidden sm:inline-flex"
        >
          <svg viewBox="0 0 24 24" class="size-4 fill-current" aria-hidden="true">
            <path
              fill-rule="evenodd"
              clip-rule="evenodd"
              d="M12 0C5.37 0 0 5.506 0 12.303c0 5.445 3.435 10.043 8.205 11.674.6.107.825-.262.825-.585 0-.292-.015-1.261-.015-2.291C6 21.67 5.22 20.346 4.98 19.654c-.135-.354-.72-1.446-1.23-1.738-.42-.23-1.02-.8-.015-.815.945-.015 1.62.892 1.845 1.261 1.08 1.86 2.805 1.338 3.495 1.015.105-.8.42-1.338.765-1.645-2.67-.308-5.46-1.37-5.46-6.075 0-1.338.465-2.446 1.23-3.307-.12-.308-.54-1.569.12-3.26 0 0 1.005-.323 3.3 1.26.96-.276 1.98-.415 3-.415s2.04.139 3 .416c2.295-1.6 3.3-1.261 3.3-1.261.66 1.691.24 2.952.12 3.26.765.861 1.23 1.953 1.23 3.307 0 4.721-2.805 5.767-5.475 6.075.435.384.81 1.122.81 2.276 0 1.645-.015 2.968-.015 3.383 0 .323.225.707.825.585a12.047 12.047 0 0 0 5.919-4.489A12.536 12.536 0 0 0 24 12.304C24 5.505 18.63 0 12 0Z"
            />
          </svg>
          <span class="lg:sr-only xl:not-sr-only">GitHub</span>
        </a>
        <.theme_toggle class="hidden lg:flex" />
        <a
          href="/playground"
          class="btn btn-primary shadow-sm min-h-11 lg:min-h-0 lg:h-8 lg:btn-sm"
        >
          Try it <.icon name="hero-arrow-right-micro" class="size-4" />
        </a>

        <details class="disclosure lg:hidden dropdown dropdown-end" id="mobile-nav">
          <summary
            class="btn btn-ghost btn-square min-h-11 min-w-11 h-11 w-11"
            aria-label="Open navigation menu"
          >
            <svg
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
              stroke-linecap="round"
              stroke-linejoin="round"
              class="size-5"
              aria-hidden="true"
            >
              <line x1="3" y1="6" x2="21" y2="6" />
              <line x1="3" y1="12" x2="21" y2="12" />
              <line x1="3" y1="18" x2="21" y2="18" />
            </svg>
          </summary>
          <ul class="menu menu-lg dropdown-content mt-2 z-40 w-60 p-2 shadow-lg bg-base-100 rounded-box border border-base-300/60 [&_li>*]:min-h-11">
            <li>
              <.link
                navigate="/playground"
                class={@active == :playground && "active text-primary bg-primary/10"}
              >
                Playground
              </.link>
            </li>
            <li>
              <.link
                navigate="/memory"
                class={@active == :memory && "active text-primary bg-primary/10"}
              >
                Memory
              </.link>
            </li>
            <li>
              <.link
                navigate="/tour"
                class={@active == :tour && "active text-primary bg-primary/10"}
              >
                Tour
              </.link>
            </li>
            <li>
              <.link
                navigate="/reference/opcodes"
                class={@active == :opcodes && "active text-primary bg-primary/10"}
              >
                Opcodes
              </.link>
            </li>
            <li>
              <.link
                navigate="/reference/stdlib"
                class={@active == :stdlib && "active text-primary bg-primary/10"}
              >
                Standard library
              </.link>
            </li>
            <li>
              <.link
                navigate="/benchmarks"
                class={@active == :benchmarks && "active text-primary bg-primary/10"}
              >
                Benchmarks
              </.link>
            </li>
            <li>
              <.link
                navigate="/about"
                class={@active == :about && "active text-primary bg-primary/10"}
              >
                About
              </.link>
            </li>
            <li><a href="https://hexdocs.pm/lua" target="_blank">Docs</a></li>
            <li><a href="https://github.com/deviceio/lua" target="_blank">GitHub</a></li>
            <li class="menu-title pt-3 pb-1 text-[10px] uppercase tracking-[0.12em]">
              Theme
            </li>
            <li class="!min-h-0">
              <div class="flex justify-center !p-1">
                <.theme_toggle />
              </div>
            </li>
          </ul>
        </details>
      </div>
    </header>
    """
  end

  attr :href, :string, required: true
  attr :active, :boolean, default: false
  slot :inner_block, required: true

  def nav_link(assigns) do
    ~H"""
    <.link
      navigate={@href}
      class={[
        "btn btn-ghost btn-sm font-medium px-2 xl:px-3",
        @active && "text-primary bg-primary/10"
      ]}
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  def site_footer(assigns) do
    ~H"""
    <footer class="border-t border-base-300/60 mt-16 sm:mt-24 pt-8 sm:pt-12 pb-8 px-4 sm:px-6 lg:px-8">
      <div class="mx-auto max-w-7xl">
        <div class="grid grid-cols-1 sm:grid-cols-4 gap-y-3 sm:gap-y-6 gap-x-8 mb-8 sm:mb-10">
          <div class="mb-2 sm:mb-0">
            <div class="group flex items-center gap-2 mb-3">
              <.lua_mark class="h-6 w-6" id="footer" />
              <span class="font-semibold tracking-tight">
                Lua<span class="text-primary">.ex</span>
              </span>
            </div>
            <p class="text-sm text-base-content/60 leading-relaxed">
              An Elixir-native Lua 5.3 VM. Scriptable, sandboxed, agent-ready.
            </p>
          </div>

          <.footer_section title="Product">
            <li>
              <.link navigate={~p"/playground"} class="text-base-content/70 hover:text-primary">
                Playground
              </.link>
            </li>
            <li>
              <.link navigate={~p"/memory"} class="text-base-content/70 hover:text-primary">
                Memory
              </.link>
            </li>
            <li>
              <.link navigate={~p"/tour"} class="text-base-content/70 hover:text-primary">
                Tour
              </.link>
            </li>
            <li>
              <.link
                navigate={~p"/reference/opcodes"}
                class="text-base-content/70 hover:text-primary"
              >
                Opcode reference
              </.link>
            </li>
            <li>
              <.link
                navigate={~p"/reference/stdlib"}
                class="text-base-content/70 hover:text-primary"
              >
                Standard library
              </.link>
            </li>
            <li>
              <.link navigate={~p"/benchmarks"} class="text-base-content/70 hover:text-primary">
                Benchmarks
              </.link>
            </li>
            <li>
              <.link navigate={~p"/about"} class="text-base-content/70 hover:text-primary">
                About
              </.link>
            </li>
          </.footer_section>

          <.footer_section title="Resources">
            <li>
              <a
                href="https://hexdocs.pm/lua"
                target="_blank"
                class="text-base-content/70 hover:text-primary"
              >
                HexDocs
              </a>
            </li>
            <li>
              <a
                href="https://hex.pm/packages/lua"
                target="_blank"
                class="text-base-content/70 hover:text-primary"
              >
                Hex.pm
              </a>
            </li>
            <li>
              <a
                href="https://github.com/deviceio/lua/blob/main/CHANGELOG.md"
                target="_blank"
                class="text-base-content/70 hover:text-primary"
              >
                Changelog
              </a>
            </li>
            <li>
              <a
                href="https://github.com/deviceio/lua/blob/main/ROADMAP.md"
                target="_blank"
                class="text-base-content/70 hover:text-primary"
              >
                Roadmap
              </a>
            </li>
          </.footer_section>

          <.footer_section title="Community">
            <li>
              <a
                href="https://github.com/deviceio/lua"
                target="_blank"
                class="text-base-content/70 hover:text-primary"
              >
                GitHub
              </a>
            </li>
            <li>
              <a
                href="https://github.com/deviceio/lua/issues"
                target="_blank"
                class="text-base-content/70 hover:text-primary"
              >
                Report an issue
              </a>
            </li>
            <li>
              <a
                href="https://elixirforum.com/"
                target="_blank"
                class="text-base-content/70 hover:text-primary"
              >
                Elixir Forum
              </a>
            </li>
          </.footer_section>
        </div>

        <div class="pt-6 border-t border-base-300/40 flex flex-col sm:flex-row items-center justify-between gap-3 text-xs text-base-content/50">
          <span>
            Built at
            <a
              href="https://device.io"
              target="_blank"
              class="link link-hover text-base-content/70"
            >
              Device.io
            </a>
            &middot; standing on the shoulders of
            <a
              href="https://github.com/rvirding/luerl"
              target="_blank"
              class="link link-hover text-base-content/70"
            >
              Luerl
            </a>
            and three decades of Lua.
          </span>
          <span>v{Website.LuaSandbox.lua_version()} &middot; Apache 2.0 licensed</span>
        </div>
      </div>
    </footer>
    """
  end

  attr :title, :string, required: true
  slot :inner_block, required: true

  defp footer_section(assigns) do
    ~H"""
    <details class="disclosure group sm:hidden border-b border-base-300/40 [&[open]>summary>svg]:rotate-180">
      <summary class="flex items-center justify-between min-h-11 py-2 cursor-pointer list-none [&::-webkit-details-marker]:hidden">
        <span class="text-xs font-bold uppercase tracking-wider text-base-content/70">
          {@title}
        </span>
        <.icon
          name="hero-chevron-down-micro"
          class="size-5 text-base-content/60 transition-transform"
        />
      </summary>
      <ul class="space-y-2 text-sm pb-3">
        {render_slot(@inner_block)}
      </ul>
    </details>

    <div class="hidden sm:block">
      <h3 class="text-xs font-bold uppercase tracking-wider text-base-content/50 mb-3">
        {@title}
      </h3>
      <ul class="space-y-2 text-sm">
        {render_slot(@inner_block)}
      </ul>
    </div>
    """
  end

  attr :class, :string, default: ""
  attr :id, :string, default: "sm", doc: "tells apart the marks on one page"

  def lua_mark(assigns) do
    ~H"""
    <svg viewBox="0 0 64 64" class={["lua-mark overflow-visible", @class]} aria-hidden="true">
      <defs>
        <linearGradient id={"lua-mark-grad-#{@id}"} x1="0" x2="1" y1="0" y2="1">
          <stop offset="0%" stop-color="var(--lua-drop-from)" />
          <stop offset="100%" stop-color="var(--lua-drop-to)" />
        </linearGradient>
        <mask id={"lua-crescent-mask-#{@id}"}>
          <rect width="64" height="64" fill="white" />
          <circle cx="42" cy="28" r="14" fill="black" />
        </mask>
      </defs>
      <path
        d="M 32 4 Q 12 24 12 36 A 20 20 0 0 0 52 36 Q 52 24 32 4 Z"
        fill={"url(#lua-mark-grad-#{@id})"}
        mask={"url(#lua-crescent-mask-#{@id})"}
      />
      <g class="lua-mark-satellite">
        <circle cx="52" cy="12" r="3.25" fill="var(--lua-satellite)" />
      </g>
    </svg>
    """
  end

  attr :class, :string, default: ""

  @doc """
  Device.io logo lockup. The logo is multi-colour, so it ships as two static
  files, one with dark text and one with white text. CSS in app.css shows the
  one that matches the active theme.
  """
  def device_io_logo(assigns) do
    ~H"""
    <img
      src={~p"/images/device-io-logo-light.svg"}
      alt="Device.io"
      width="1176"
      height="295"
      class={["device-io-logo-on-light", @class]}
    />
    <img
      src={~p"/images/device-io-logo-dark.svg"}
      alt="Device.io"
      width="1176"
      height="295"
      class={["device-io-logo-on-dark", @class]}
    />
    """
  end

  attr :class, :string, default: ""

  def lua_orbit(assigns) do
    ~H"""
    <svg viewBox="0 0 64 64" class={["overflow-visible", @class]} aria-hidden="true">
      <defs>
        <linearGradient id="lua-mark-grad-lg" x1="0" x2="1" y1="0" y2="1">
          <stop offset="0%" stop-color="var(--lua-drop-from)" />
          <stop offset="100%" stop-color="var(--lua-drop-to)" />
        </linearGradient>
        <mask id="lua-crescent-mask-lg">
          <rect width="64" height="64" fill="white" />
          <circle cx="42" cy="28" r="14" fill="black" />
        </mask>
        <filter id="lua-satellite-glow-lg" x="-200%" y="-200%" width="500%" height="500%">
          <feGaussianBlur stdDeviation="1.2" />
        </filter>
      </defs>
      <circle
        cx="32"
        cy="32"
        r="28.3"
        fill="none"
        stroke="var(--lua-drop-from)"
        stroke-opacity="0.22"
        stroke-width="0.4"
      />
      <path
        d="M 32 4 Q 12 24 12 36 A 20 20 0 0 0 52 36 Q 52 24 32 4 Z"
        fill="url(#lua-mark-grad-lg)"
        mask="url(#lua-crescent-mask-lg)"
      />
      <g class="lua-orbit-satellite">
        <circle
          cx="52"
          cy="12"
          r="6"
          fill="var(--lua-satellite)"
          fill-opacity="0.35"
          filter="url(#lua-satellite-glow-lg)"
        />
        <circle cx="52" cy="12" r="3.25" fill="var(--lua-satellite)" />
      </g>
    </svg>
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={show(".phx-client-error #client-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
        <span class="mt-1 block">
          {gettext("If this stays, your network may be blocking WebSockets.")}
        </span>
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={show(".phx-server-error #server-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
        <span class="mt-1 block">
          {gettext("If this stays, your network may be blocking WebSockets.")}
        </span>
      </.flash>
    </div>
    """
  end

  attr :class, :string, default: ""

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  Dark is the canonical default; the moon button is marked with a small
  primary dot to signal that.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class={[
      "card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full",
      @class
    ]}>
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        title="Follow system"
        aria-label="Follow system theme"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        title="Light"
        aria-label="Light theme"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="relative flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        title="Dark (default)"
        aria-label="Dark theme (default)"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
        <span
          aria-hidden="true"
          class="absolute top-1 right-1.5 size-1.5 rounded-full bg-primary shadow-[0_0_4px_var(--color-primary)]"
        />
      </button>
    </div>
    """
  end
end
