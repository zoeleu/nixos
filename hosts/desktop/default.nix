# Desktop PC: AMD Radeon RX 9060 XT, 1440p @ 280 Hz, Plasma.
# NixOS on its own drive (the Samsung SATA SSD is a VM's disk, see Incus);
# LUKS full-disk encryption
# unlocked by passphrase at boot, then automatic login into zoe.
#
# Installed with the installer ISO (`install-nixos`, see installer/), which
# partitions the disk per ./disko.nix and writes ./hardware-configuration.nix
# and ./disk.nix. (ci.nix is the build-only profile CI used before those
# existed; it is unused now.)
{ config, lib, pkgs, inputs, ciBuild ? false, ... }:

let
  # Affinity v3 (Photo/Designer/Publisher in one app) from affinity-nix,
  # built with that flake's own nixpkgs so Wine and the prefix layers come
  # from cache.forall.systems. Its `packages` output refuses unfree, hence
  # the overlay on an unfree-allowed import of the same nixpkgs.
  affinity = (import inputs.affinity-nix.inputs.nixpkgs {
    system = pkgs.stdenv.hostPlatform.system;
    config.allowUnfree = true;
    overlays = [ inputs.affinity-nix.overlays.default ];
  }).affinity-v3;
in
{
  # The kernel (kernel.nix, Zen) comes prebuilt from cache.nixos.org;
  # modules/ci.nix still lists it, so CI only downloads it.
  ci.heavyPackages = {
    claude-desktop = inputs.claude-desktop.packages.${pkgs.stdenv.hostPlatform.system}.default;
    inherit (pkgs) codex; # overlays/codex.nix, so never in cache.nixos.org
    # Zed's flake; usually fetched from zed.cachix.org, built by CI when not
    zed = config.home-manager.users.zoe.programs.zed-editor.package;
    # Wine comes from cache.forall.systems; the prefix with Affinity installed
    # in it is never in a public cache, so CI builds it (unfree: our Attic only)
    inherit affinity;
  };

  # Zed's own binary cache, for the zed flake input, and affinity-nix's,
  # for its Wine (CI uses both too)
  nix.settings.substituters = [ "https://zed.cachix.org" "https://cache.forall.systems" ];
  nix.settings.trusted-public-keys = [
    "zed.cachix.org-1:/pHQ6dpMsAZk2DiP4WCL0p9YDNKWj2Q5FL20bNmw1cU="
    "cache.forall.systems:5PmD7QO4MSF8YgyRZtkSGXRDo96H3bybIf2SsQh8ScI="
  ];

  imports = [
    ./kde-apps.nix
    ./ai.nix          # local LLMs: ROCm, Ollama, llama.cpp, LM Studio
    ./kernel.nix      # Zen kernel (prebuilt), mitigations, writeback limits
    ./priorities.nix  # desktop > apps/games > services, builds, VMs
    ./vm-disks.nix    # whole host disks given to Incus VMs (Samsung SSD -> baseplate-dev)
    inputs.claude-desktop.nixosModules.default
  ] ++ lib.optionals (!ciBuild) [
    ./hardware-configuration.nix # generated with --no-filesystems: disko owns the disks
    ./disko.nix
    ./disk.nix                   # which disk; written by the installer
    inputs.disko.nixosModules.disko
  ];

  # Compressed swap in RAM (zstd, measured ~2.8:1 here), used before the
  # 32 GB swap partition. As big as RAM: the size is how much may go in, not
  # RAM set aside, and full it costs ~11 GB. At the default 50% it filled up
  # with a dev VM, Chrome and agents running, and what spilled to the SSD was
  # the newest pages, not the coldest. A new size applies at the next boot.
  zramSwap = {
    enable = true;
    memoryPercent = 100;
  };
  boot.kernel.sysctl = {
    # Reading back from zram costs microseconds, re-reading a file from disk
    # far more, so prefer swapping over dropping the file cache (default 60
    # left ~1 GB of cache, and programs stuttered back in from disk)
    "vm.swappiness" = 180;
    # No swap readahead: nothing is sequential in zram, and the 8 pages it
    # reads by default are 7 decompressed for nothing
    "vm.page-cluster" = 0;
    # Reclaim in the background earlier (~1.25% of RAM free instead of 0.1%),
    # so programs asking for memory rarely have to wait for it themselves;
    # the boost only helps against fragmentation on spinning swap
    "vm.watermark_scale_factor" = 125;
    "vm.watermark_boost_factor" = 0;
  };

  # BFQ I/O scheduler on every disk (SATA SSD/HDD, NVMe, SD): keeps the
  # desktop responsive while something else hammers the disk (game installs,
  # nix builds), at a small throughput cost on fast NVMe. It is a module in
  # the stock kernel, so load it before the udev rule asks for it. LUKS/dm
  # devices have no scheduler of their own; the disk under them gets BFQ.
  boot.kernelModules = [ "bfq" ];
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sd[a-z]*|nvme[0-9]*n[0-9]*|mmcblk[0-9]*", ATTR{queue/scheduler}="bfq"
  '';

  # --- Bluetooth (Plasma's Bluetooth settings; audio goes through PipeWire,
  # enabled for all machines in modules/common.nix) ---
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
    settings.General.Experimental = true; # show headset/controller battery levels
  };

  # --- Boot ---
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  # Windows 11 lives on its own disk (the Samsung 850 EVO SATA SSD) with its
  # own ESP. systemd-boot only finds Windows on the ESP it booted from, so
  # this menu entry starts the UEFI shell, whose startup.nsh (it runs the
  # one next to shell.efi) looks through every filesystem for Windows' boot
  # manager. Searching instead of a fixed handle (what
  # boot.loader.systemd-boot.windows wants) keeps working when the firmware
  # renumbers disks, e.g. with a USB stick plugged in.
  boot.loader.systemd-boot.extraFiles = {
    "efi/windows/shell.efi" = "${pkgs.edk2-uefi-shell}/shell.efi";
    "efi/windows/startup.nsh" = pkgs.writeText "windows-startup.nsh" ''
      @echo -off
      # Firmware may have started only the disk it booted from
      connect -r
      map -r > NUL
      for %i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15
        if exist FS%i:\EFI\Microsoft\Boot\bootmgfw.efi then
          FS%i:\EFI\Microsoft\Boot\bootmgfw.efi
        endif
      endfor
      echo "Windows Boot Manager not found on any disk."
      pause
    '';
  };
  boot.loader.systemd-boot.extraEntries."windows.conf" = ''
    title Windows 11
    efi /efi/windows/shell.efi
    options -nointerrupt -nomap -noversion -delay 0
    sort-key o_windows
  '';
  # Boot splash (themed in modules/branding.nix); it shows the disk
  # passphrase prompt itself, typed on the keyboard as before
  boot.plymouth.enable = true;

  # --- GPU: AMD Radeon RX 9060 XT (RDNA 4) ---
  hardware.graphics = {
    enable = true;
    enable32Bit = true; # Steam / 32-bit games
  };
  hardware.amdgpu.initrd.enable = true; # native resolution from early boot
  hardware.amdgpu.overdrive.enable = true; # allow LACT to tune power/clocks/fans
  services.lact.enable = true; # GPU monitor + fan curve / undervolt GUI
  # 2560x1440 @ 280 Hz and VRR (FreeSync) are set in Plasma's display
  # settings; nothing needed here.

  # --- Desktop: Plasma + Plasma Login Manager ---
  services.desktopManager.plasma6.enable = true;
  services.displayManager.plasma-login-manager.enable = true;
  # The disk passphrase at boot is the gate, so log straight into zoe
  services.displayManager.autoLogin = {
    enable = true;
    user = "zoe";
  };
  environment.sessionVariables.NIXOS_OZONE_WL = "1"; # Electron apps on Wayland

  # --- SSH: key only ---
  services.openssh.settings.KbdInteractiveAuthentication = false;

  # --- sudo: no password for zoe (wheel) ---
  # The disk passphrase is the gate on this machine and SSH is key-only.
  # Anything running as zoe can become root, so untrusted code and AI agents
  # belong in Incus VMs / Podman, not in zoe's session.
  security.sudo.wheelNeedsPassword = false;

  # --- Gaming ---
  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
    extraCompatPackages = [ pkgs.proton-ge-bin ];
  };
  programs.gamemode.enable = true;
  programs.gamescope = {
    enable = true;
    capSysNice = true;
  };

  # --- VMs for AI agents: Incus ---
  # zoe is in "incus" (not "incus-admin"): her own restricted Incus project,
  # can create/delete containers and VMs but not touch the host. Safe to let
  # agents running as zoe drive it. VMs balloon: free guest memory goes back
  # to the host (free page reporting, which Incus turns on for every VM
  # since 7.6; the 7.0 LTS doesn't have it).
  virtualisation.incus = {
    enable = true;
    # Feature releases, not the module's default incus-lts. One-way: the
    # database only migrates forward, so going back to 7.0 LTS isn't supported.
    package = pkgs.incus;
    preseed = {
      networks = [{
        name = "incusbr0";
        type = "bridge";
        config = {
          "ipv4.address" = "10.18.0.1/24";
          "ipv4.nat" = "true";
        };
      }];
      storage_pools = [{
        name = "default";
        driver = "dir";
      }];
      profiles = [{
        name = "default";
        devices = {
          eth0 = { name = "eth0"; network = "incusbr0"; type = "nic"; };
          root = { path = "/"; pool = "default"; type = "disk"; };
        };
      }];
    };
  };
  # Incus and its VMs run in vms.slice, below the desktop: ./priorities.nix
  networking.nftables.enable = true; # required by Incus
  # incusbr0 is the preseed bridge; zoe's restricted project doesn't use it
  # but gets its own, incusbr-<uid>, from incus-user. Its VMs need DHCP and
  # DNS from the host, which the firewall drops unless allowed. Only those:
  # the VMs run untrusted agents, so they must not reach the host's other
  # listeners (sshd, T3 Code on 0.0.0.0:3773, KDE Connect, ...), which a
  # trusted interface would expose. Host -> VM (ssh <name>.incus) and
  # VM -> internet are unaffected.
  networking.firewall.interfaces = lib.genAttrs [ "incusbr0" "incusbr-1000" ] (_: {
    allowedUDPPorts = [ 53 67 547 ]; # DNS, DHCP, DHCPv6
    allowedTCPPorts = [ 53 ];
  });
  # Everything is open to the tailnet and to the home LAN (192.168.1.0/24).
  # The LAN rule skips the Incus bridges so a VM can't get in by spoofing
  # a 192.168.1.x source address.
  networking.firewall.trustedInterfaces = [ "tailscale0" ];
  networking.firewall.extraInputRules = ''
    iifname != "incusbr*" ip saddr 192.168.1.0/24 accept
  '';
  # The ISP drops traffic to the Cloudflare IPs this Epic/Unreal host resolves
  # to (104.18.20.177, 104.18.21.177) while other Cloudflare IPs work, so pin
  # it to one that answers. Remove once
  # `curl -m 10 --resolve static-assets-prod.unrealengine.com:443:104.18.20.177 https://static-assets-prod.unrealengine.com/`
  # gets a reply (a 403 counts) instead of timing out.
  networking.hosts."104.18.20.94" = [ "static-assets-prod.unrealengine.com" ];
  # Instances are reachable from the host as <name>.incus (ssh baseplate-dev.incus).
  # The bridge's dnsmasq already answers for them; systemd-resolved sends
  # only *.incus queries there, everything else still goes to Tailscale's
  # MagicDNS. The bridge address is picked by incus-user, so read it at runtime.
  services.resolved.enable = true;
  systemd.services.incus-dns-user = let
    dev = "sys-subsystem-net-devices-incusbr\\x2d1000.device";
  in {
    description = "Resolve *.incus through zoe's Incus bridge";
    bindsTo = [ dev ];
    after = [ dev "systemd-resolved.service" ];
    wantedBy = [ dev ];
    path = [ config.systemd.package pkgs.iproute2 pkgs.gawk ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      for _ in $(seq 30); do
        addr=$(ip -4 -o addr show dev incusbr-1000 | awk '{ split($4, a, "/"); print a[1]; exit }')
        [ -n "$addr" ] && break
        sleep 1
      done
      [ -n "$addr" ] || { echo "incusbr-1000 has no IPv4 address" >&2; exit 1; }
      resolvectl dns incusbr-1000 "$addr"
      resolvectl domain incusbr-1000 '~incus'
      resolvectl dnssec incusbr-1000 off
      resolvectl dnsovertls incusbr-1000 off
    '';
    postStop = "resolvectl revert incusbr-1000 || true";
  };

  # --- Containers: rootless Podman with a Docker-compatible CLI ---
  virtualisation.podman = {
    enable = true;
    dockerCompat = true; # `docker` command -> podman
    defaultNetwork.settings.dns_enabled = true; # containers resolve each other by name
  };

  # --- NFC: PN532 reader on a CP2102 USB-serial adapter (libnfc) ---
  # nfc-list, nfc-poll, nfc-mfclassic... find the reader through
  # /etc/nfc/libnfc.conf. The udev rule gives the adapter a fixed name
  # (ttyUSB numbers change) and lets whoever sits at the machine open it,
  # so no dialout group is needed.
  # numbered below 73: that's where udev turns the uaccess tag into access
  services.udev.packages = [
    (pkgs.writeTextDir "lib/udev/rules.d/70-pn532.rules" ''
      SUBSYSTEM=="tty", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60", SYMLINK+="pn532", TAG+="uaccess"
    '')
  ];
  environment.etc."nfc/libnfc.conf".text = ''
    allow_autoscan = false
    device.name = "PN532 (CP2102)"
    device.connstring = "pn532_uart:/dev/pn532"
  '';

  # --- Flatpak + Flathub ---
  services.flatpak.enable = true;
  systemd.services.flatpak-flathub = {
    description = "Add the Flathub Flatpak remote";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [ pkgs.flatpak ];
    serviceConfig.Type = "oneshot";
    script = "flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo";
  };

  # --- Claude Desktop (github:patrickjaja/claude-desktop-extra) ---
  programs.claude-desktop-extra = {
    kvmAccess.enable = true; # local Cowork VM (/dev/kvm, /dev/vhost-vsock)
    tpmAccess.enable = true; # device key in the TPM (/dev/tpmrm0 only); the TPM
                             # doesn't hold the disk key on this machine
  };
  # Claude Code's sign-in token (`claude setup-token`), read by the `claude`
  # wrapper in ./home.nix; only zoe can read it
  sops.secrets.claude-code-oauth-token = {
    sopsFile = ../../secrets/claude-code.yaml;
    key = "oauth-token";
    owner = "zoe";
    mode = "0400";
  };

  # Keeps Claude Desktop (and other apps) signed in outside GNOME
  services.gnome.gnome-keyring.enable = true;

  users.users.zoe.extraGroups = [ "incus" ];

  # Lets zoe drive tailscaled without sudo, so the tray icon
  # (services.tailscale-systray in ./home.nix) can connect/disconnect
  services.tailscale.extraSetFlags = [ "--operator=zoe" ];

  # T3 Code's local web server, available over HTTPS within the tailnet.
  systemd.services.t3code-serve = {
    description = "Serve T3 Code over Tailscale";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    requires = [ "tailscaled.service" ];
    after = [ "network-online.target" "tailscaled.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${config.services.tailscale.package}/bin/tailscale serve --bg --yes --https=3773 http://127.0.0.1:3773";
      Restart = "on-failure";
      RestartSec = "10s";
    };
  };

  # --- Apps ---
  fonts.packages = [ pkgs.cascadia-code ];

  environment.systemPackages = with pkgs; [
    inputs.claude-desktop.packages.${pkgs.stdenv.hostPlatform.system}.default
    inputs.delta.packages.${pkgs.stdenv.hostPlatform.system}.delta # Delta (flake.nix)
    affinity # Affinity v3 under Wine (top of this file); Photo = "Pixel" persona
    google-chrome
    # ChatGPT desktop app (OpenAI's Linux build; includes the Codex app),
    # using nixpkgs' codex (overlays/codex.nix) instead of its bundled copy.
    # The coding agents themselves are in ./home.nix.
    chatgpt
    wireguard-tools # `wg`, for Discord's GoLiveBypass tunnel (./home.nix)
    poppler-utils # pdftotext, pdftoppm
    ripgrep
    htop
    uv
    # like build-essential / base-devel
    gcc
    gnumake
    cmake
    ninja
    clang # second C/C++ compiler
    gdb
    binutils
    pkg-config
    autoconf
    automake
    libtool
    bison
    flex
    m4
    patch
    gettext
    bun
    nodejs_26 # current LTS
    python3
    podman-compose
    mangohud
    prismlauncher
    hydralauncher # game launcher (no Home Manager module for it)
    usbutils # lsusb
    libnfc   # NFC tools; reader set up above
    jq
    gh # GitHub CLI (PRs, issues, CI runs)
  ];

  home-manager.users.zoe = {
    imports = [ ./home.nix ];
    # Zed from its official flake (https://wiki.nixos.org/wiki/Zed)
    programs.zed-editor = {
      enable = true;
      package = inputs.zed.packages.${pkgs.stdenv.hostPlatform.system}.default;
    };
    home.stateVersion = "26.11"; # first install's version, never change
  };

  system.stateVersion = "26.11"; # first install's version, never change
}
