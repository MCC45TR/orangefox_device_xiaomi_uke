%global device_dir src/device/xiaomi/uke
%global control_dir %{device_dir}/recoveryctl

Name:           uke-recoveryctl
Version:        1.0.0
Release:        1%{?dist}
Summary:        Native storage inspection and backup tools for Uke recovery
License:        Apache-2.0 AND MIT
URL:            https://github.com/MCC45TR/orangefox_device_xiaomi_uke
Source0:        %{name}-%{version}.tar.xz
ExclusiveArch:  aarch64
BuildRequires:  cmake gcc-c++ ninja-build openssl-devel zlib-devel xz-devel libzstd-devel
BuildRequires:  bash coreutils diffutils findutils gawk grep jq sed tar xz

%description
Native Fedora command-line tools for inspecting Uke storage and creating,
verifying and restoring exact chunked backups. The Fedora build can run
from an independent recovery root with a persistent operation coordinator.

%prep
%autosetup
sha256sum --check --strict --quiet SOURCE-FILES.sha256
grep -Fxq 'inline constexpr char recoveryctl_version[] = "%{version}";' %{control_dir}/release.hpp

%build
%set_build_flags
cmake -S %{control_dir} -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DBUILD_TESTING=OFF -DUKE_JSONCPP_SOURCE="$PWD/vendor/jsoncpp"
ninja -C build %{?_smp_mflags} uke-recoveryctl

%install
install -Dm0755 build/uke-recoveryctl %{buildroot}%{_bindir}/uke-recoveryctl

%check
test "$(%{buildroot}%{_bindir}/uke-recoveryctl --version)" = "uke-recoveryctl %{version}"
mkdir -m 0700 -- "$PWD/check"
TMPDIR="$PWD/check" URE_OPERATION_COORDINATOR="$PWD/check/coordinator" \
    UKE_RECOVERYCTL_BINARY="%{buildroot}%{_bindir}/uke-recoveryctl" bash tests/check-backup.sh

%files
%license %{control_dir}/LICENSE-APACHE vendor/jsoncpp/LICENSE
%doc SOURCE-REVISIONS
%{_bindir}/uke-recoveryctl

%changelog
* Thu Dec 03 2026 MCC45TR <MCC45TR@users.noreply.github.com> - 1.0.0-1
- Package the native storage and backup CLI for Fedora recovery.
