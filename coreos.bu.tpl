variant: fcos
version: 1.6.0

passwd:
  users:
    - name: {{ op://homelab/server/username }}
      password_hash: "{{ op://homelab/server/password_hash }}"
      ssh_authorized_keys:
        - "{{ op://Private/SSH Key/public key }} {{ op://Private/SSH Key/email }}"
      groups:
        - sudo
        - wheel
        - docker


storage:
  disks:
    - device: $inject_drive0
      wipe_table: false
      partitions:
        - label: root
          number: 4
          size_mib: 32768
          resize: true

        - label: swap
          number: 5
          size_mib: 32768

        - label: backup
          number: 6
          size_mib: 65536

        - label: log
          number: 7

    - device: $inject_drive1
      partitions:
        - label: data-1
          number: 1

    - device: $inject_drive2
      partitions:
        - label: data-2
          number: 1


  raid:
    - name: md-data
      level: raid1
      devices:
        - /dev/disk/by-partlabel/data-1
        - /dev/disk/by-partlabel/data-2


  filesystems:
    - device: /dev/md/md-data
      path: /var
      format: xfs
      wipe_filesystem: false
      with_mount_unit: true

    - device: /dev/disk/by-partlabel/swap
      format: swap
      wipe_filesystem: true
      with_mount_unit: true

    - device: /dev/disk/by-partlabel/backup
      path: /var/backup
      label: log
      format: xfs
      wipe_filesystem: false
      with_mount_unit: true

    - device: /dev/disk/by-partlabel/log
      path: /var/log
      label: log
      format: xfs
      wipe_filesystem: false
      with_mount_unit: true


  files:
    - path: /etc/hostname
      mode: 0644
      contents:
        inline: helium

    - path: /etc/hosts
      append:
        - inline: {{ op://homelab/nfs/IP }} {{ op://homelab/nfs/URL }}

    - path: /etc/zincati/config.d/55-updates-strategy.toml
      overwrite: true
      contents:
        inline: |
          [updates]
          strategy = "periodic"
          [updates.periodic]
          time_zone = "America/New_York"
          [[updates.periodic.window]]
          days = [ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" ]
          start_time = "05:00"
          length_minutes = 30

    - path: /etc/modprobe.d/disable-bluetooth.conf
      mode: 0644
      overwrite: true
      contents:
        inline: |
          blacklist btusb
          blacklist btmtk
          install btusb /bin/false

    - path: /etc/profile.d/zz-default-editor.sh
      overwrite: true
      contents:
        inline: |
          export EDITOR=vim

    - path: /etc/ssh/sshd_config.d/10-maxstartups.conf
      mode: 0644
      overwrite: true
      contents:
        inline: |
          MaxStartups 150:30:200

    - path: /etc/tailscale.authkey
      overwrite: true
      mode: 0400
      contents:
        inline: "{{ op://homelab/tailscale ephemeral authkey/credential }}?preauthorized=true"

    # tailscale ships as a systemd-sysext (community sysext from fedora-sysexts).
    # Pin an exact build at provision time; systemd-sysupdate (below) moves it
    # forward over time. Keep the version/fedora-major in sync with the fcos
    # stream (fc45 = CoreOS 45.x). Available builds + checksums:
    #   https://extensions.fcos.fr/community/tailscale/SHA256SUMS
    - path: /var/lib/extensions.d/tailscale-1.104.7-1-45-x86-64.raw
      contents:
        source: "https://extensions.fcos.fr/community/tailscale/tailscale-1.104.7-1-45-x86-64.raw"

    # systemd-sysupdate transfer: auto-updates the tailscale sysext to the
    # latest build for this host's Fedora major (%w) and arch (%a). Applied by
    # systemd-sysupdate-update.timer (enabled below); the new image becomes
    # active on the next sysext merge at boot.
    - path: /etc/sysupdate.d/tailscale.transfer
      mode: 0644
      contents:
        inline: |
          [Transfer]
          Verify=false

          [Source]
          Type=url-file
          Path=https://extensions.fcos.fr/community/tailscale/
          MatchPattern=tailscale-@v-%w-%a.raw

          [Target]
          InstancesMax=2
          Type=regular-file
          Path=/var/lib/extensions.d/
          MatchPattern=tailscale-@v-%w-%a.raw
          CurrentSymlink=/var/lib/extensions/tailscale.raw


  # enable doesn't work, so we have to manually create the link to ensure tailscale starts
  links:
    - path: /etc/systemd/system/multi-user.target.wants/tailscaled.service
      target: /usr/lib/systemd/system/tailscaled.service


systemd:
  units:
    - name: serial-getty@ttyS0.service
      dropins:
      - name: autologin-core.conf
        contents: |
          [Service]
          ExecStart=
          ExecStart=-/usr/sbin/agetty --autologin core --noclear %I $TERM

    - name: rpm-ostree-install-vim.service
      enabled: true
      contents: |
        [Unit]
        Description=Layer vim with rpm-ostree
        Wants=network-online.target
        After=network-online.target
        Before=zincati.service
        ConditionPathExists=!/var/lib/%N.stamp

        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStart=/usr/bin/rpm-ostree install -y --allow-inactive vim
        ExecStart=/bin/touch /var/lib/%N.stamp

        [Install]
        WantedBy=multi-user.target

    # NOTE: tailscale is NOT layered via rpm-ostree. It is provided as a
    # systemd-sysext (.raw emplaced in storage.files above, merged onto /usr by
    # systemd-sysext.service at boot) and kept current by systemd-sysupdate.

    - name: rpm-ostree-install-python.service
      enabled: true
      contents: |
        [Unit]
        Description=Layer python with rpm-ostree
        Wants=network-online.target
        After=rpm-ostree-install-vim.service
        Before=zincati.service
        ConditionPathExists=!/usr/bin/python3

        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStart=/usr/bin/rpm-ostree install -y --allow-inactive python3
        ExecStart=/usr/bin/systemctl --no-block reboot

        [Install]
        WantedBy=multi-user.target

    # Merge the tailscale sysext onto /usr at boot.
    - name: systemd-sysext.service
      enabled: true

    # Weekly auto-update of sysexts via systemd-sysupdate (see the transfer
    # config in storage.files). Downloads the newest tailscale build and
    # re-points /var/lib/extensions/tailscale.raw; it activates on next boot.
    - name: systemd-sysupdate-update.timer
      enabled: true

    - name: bluetooth.service
      mask: true

    - name: bluetooth.target
      mask: true

    - name: docker.service
      enabled: true

    - name: tailscaled.service
      dropins:
      - name: 20-ephemeral.conf
        contents: |
          [Service]
          EnvironmentFile=
          ExecStart=
          ExecStart=/usr/bin/tailscaled --state=mem: --socket=/run/tailscale/tailscaled.sock --port=41641

    # TODO: use systemd credentials instead of emplacing authkey directly
    - name: tailscale-up.service
      enabled: false
      contents: |
        [Unit]
        Description=Perform headless login to tailscale
        After=tailscaled.service network-online.target
        Wants=network-online.target

        [Service]
        Type=oneshot
        ExecStart=-/usr/bin/tailscale up --authkey='file:/etc/tailscale.authkey' --advertise-tags='tag:{{ op://homelab/tailscale ephemeral authkey/advertise-tag }}' --advertise-routes='{{ op://homelab/tailscale advertise routes/routes }}'
        User=root
        RemainAfterExit=yes

    - name: tailscale-up.path
      enabled: true
      contents: |
        [Unit]
        Description=Watch tailscaled socket to trigger tailscale login
        After=tailscaled.service

        [Path]
        PathExists=/run/tailscale/tailscaled.sock
        Unit=tailscale-up.service

        [Install]
        WantedBy=multi-user.target

    - name: var-nfs.mount
      enabled: true
      contents: |
        [Unit]
        Description=NFS Mount
        After=network-online.target
        Wants=network-online.target

        [Mount]
        What={{ op://homelab/nfs/URL }}:{{ op://homelab/nfs/path }}
        Where=/var/nfs
        Type=nfs
        Options=_netdev

        [Install]
        WantedBy=multi-user.target
