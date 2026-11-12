# =====================================================================
#  SAE 5.02 - Creation des deux VM Debian sous VirtualBox
#  VM-app    : 2 vCPU, 4 Go, 30 Go, 192.168.119.118
#  VM-backup : 1 vCPU, 1 Go, 10 Go, 192.168.119.218
#
#  Carte 1 : NAT          -> acces Internet (apt, Docker)
#  Carte 2 : host-only    -> adresses fixes, joignables depuis le poste
#
#  A lancer en administrateur (lancer-creation-vms.bat le fait).
# =====================================================================

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$Racine     = Split-Path -Parent $MyInvocation.MyCommand.Definition
$Log        = Join-Path $Racine 'install.log'
$DossierIso = Join-Path $env:USERPROFILE 'Documents\sae502-iso'
$Reseau     = '192.168.119'
$MotDePasse = 'sae502'
$Utilisateur= 'ewan'

function Journal($m) {
  $l = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
  Write-Host $l
  Add-Content -Path $Log -Value $l -Encoding utf8
}

Set-Content -Path $Log -Value '' -Encoding utf8
Journal '=== DEBUT ==='

# --- 1. VBoxManage ---------------------------------------------------
$vbox = @(
  "$env:ProgramFiles\Oracle\VirtualBox\VBoxManage.exe",
  "${env:ProgramFiles(x86)}\Oracle\VirtualBox\VBoxManage.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $vbox) { Journal 'ERREUR : VBoxManage introuvable, VirtualBox est-il installe ?'; Read-Host 'Entree pour fermer'; exit 1 }
Journal "VBoxManage : $vbox"
Journal ("Version VirtualBox : " + (& $vbox --version))

# --- 2. Plage d'adresses autorisee pour le reseau host-only ----------
# VirtualBox n'autorise par defaut que 192.168.56.0/21.
$confDir = Join-Path $env:ProgramData 'VirtualBox'
$conf    = Join-Path $confDir 'networks.conf'
New-Item -ItemType Directory -Force -Path $confDir | Out-Null
$lignes = @()
if (Test-Path $conf) { $lignes = @(Get-Content $conf) }
if ($lignes -notcontains "* $Reseau.0/24") {
  if ($lignes.Count -eq 0) { Add-Content -Path $conf -Value '* 192.168.56.0/21' -Encoding ascii }
  Add-Content -Path $conf -Value "* $Reseau.0/24" -Encoding ascii
  Journal "networks.conf : plage $Reseau.0/24 autorisee"
} else {
  Journal "networks.conf : plage $Reseau.0/24 deja autorisee"
}

# --- 3. Interface host-only ------------------------------------------
function Noms-HostOnly {
  (& $vbox list hostonlyifs) | Where-Object { $_ -match '^Name:' } |
    ForEach-Object { ($_ -replace '^Name:\s*', '').Trim() }
}
function HostOnly-Avec-Ip($ip) {
  $nom = $null; $trouve = $null
  foreach ($l in (& $vbox list hostonlyifs)) {
    if ($l -match '^Name:\s*(.+)$')      { $nom = $Matches[1].Trim() }
    if ($l -match '^IPAddress:\s*(.+)$') { if ($Matches[1].Trim() -eq "$Reseau.1") { $trouve = $nom } }
  }
  return $trouve
}

$hostonly = HostOnly-Avec-Ip "$Reseau.1"
if (-not $hostonly) {
  $avant = @(Noms-HostOnly)
  & $vbox hostonlyif create | Out-Null
  $apres = @(Noms-HostOnly)
  $hostonly = @($apres | Where-Object { $avant -notcontains $_ })[0]
  if (-not $hostonly) { Journal 'ERREUR : creation de l interface host-only impossible'; Read-Host 'Entree pour fermer'; exit 1 }
  & $vbox hostonlyif ipconfig $hostonly --ip "$Reseau.1" --netmask 255.255.255.0
  Journal "Interface host-only creee : $hostonly ($Reseau.1)"
} else {
  Journal "Interface host-only existante : $hostonly"
}
# pas de DHCP : les VM ont des adresses fixes
try { & $vbox dhcpserver remove --ifname $hostonly 2>$null | Out-Null; Journal 'Serveur DHCP host-only desactive' } catch { }

# --- 4. ISO Debian ----------------------------------------------------
New-Item -ItemType Directory -Force -Path $DossierIso | Out-Null
$iso = Join-Path $DossierIso 'debian-netinst.iso'
if (Test-Path $iso) {
  Journal ("ISO deja presente : {0:N0} Mo" -f ((Get-Item $iso).Length / 1MB))
} else {
  $base = 'https://cdimage.debian.org/debian-cd/current/amd64/iso-cd/'
  Journal 'Recherche de la derniere image netinst...'
  $entetes = @{ 'User-Agent' = 'Mozilla/5.0' }
  $motif   = 'debian-[0-9][0-9.]*-amd64-netinst\.iso'
  $nomIso  = $null

  foreach ($source in @(($base + 'SHA256SUMS'), $base)) {
    try {
      $brut = (Invoke-WebRequest -UseBasicParsing -Headers $entetes $source).Content
      if ($brut -isnot [string]) { $brut = [Text.Encoding]::UTF8.GetString($brut) }
      Journal ("$source -> " + $brut.Length + ' caracteres')
      $m = [regex]::Match($brut, $motif)
      if ($m.Success) { $nomIso = $m.Value; break }
      Journal ('  rien trouve, debut du contenu : ' + ($brut.Substring(0, [Math]::Min(200, $brut.Length)) -replace "\s+", ' '))
    } catch {
      Journal ("  echec sur $source : " + $_.Exception.Message)
    }
  }

  if (-not $nomIso) { Journal 'ERREUR : nom de l ISO introuvable'; Read-Host 'Entree pour fermer'; exit 1 }
  Journal "Telechargement de $nomIso (environ 700 Mo, patience)..."
  Invoke-WebRequest -UseBasicParsing ($base + $nomIso) -OutFile $iso
  Journal ("ISO telechargee : {0:N0} Mo" -f ((Get-Item $iso).Length / 1MB))
}

# --- 5. Creation d'une VM --------------------------------------------
function Creer-VM {
  param([string]$Nom, [int]$Cpu, [int]$Ram, [int]$Disque, [string]$Ip)

  if ((& $vbox list vms) -match ([regex]::Escape('"' + $Nom + '"'))) {
    Journal "$Nom existe deja -> ignoree (supprime-la dans VirtualBox pour la recreer)"
    return
  }

  Journal "--- $Nom : creation ---"
  & $vbox createvm --name $Nom --ostype Debian_64 --register | Out-Null

  & $vbox modifyvm $Nom `
      --cpus $Cpu --memory $Ram --vram 16 `
      --nic1 nat      --nictype1 82540EM `
      --nic2 hostonly --nictype2 82540EM --hostonlyadapter2 $hostonly `
      --graphicscontroller vmsvga --rtcuseutc on --boot1 dvd --boot2 disk | Out-Null

  $vdi = Join-Path $env:USERPROFILE "VirtualBox VMs\$Nom\$Nom.vdi"
  & $vbox createmedium disk --filename $vdi --size $Disque --format VDI | Out-Null
  & $vbox storagectl   $Nom --name SATA --add sata --controller IntelAhci --portcount 2 | Out-Null
  & $vbox storageattach $Nom --storagectl SATA --port 0 --device 0 --type hdd --medium $vdi | Out-Null
  & $vbox storagectl   $Nom --name IDE  --add ide | Out-Null
  Journal "$Nom : materiel configure ($Cpu vCPU, $Ram Mo, $Disque Mo)"

  # Script joue a la fin de l'installation, encode en base64 pour eviter
  # tout probleme de guillemets entre PowerShell, VBoxManage et le preseed.
  $post = @"
set -x
IF2=`$(ls /sys/class/net | grep -E '^(en|eth)' | sort | sed -n 2p)
cat >> /etc/network/interfaces <<FIN

auto `$IF2
iface `$IF2 inet static
    address $Ip
    netmask 255.255.255.0
FIN
systemctl enable ssh
usermod -aG sudo $Utilisateur
"@
  $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($post -replace "`r`n", "`n")))

  $args = @(
    'unattended', 'install', $Nom,
    "--iso=$iso",
    "--user=$Utilisateur",
    "--password=$MotDePasse",
    '--full-user-name=Ewan Dubois',
    "--hostname=$($Nom.ToLower()).sae502.local",
    '--locale=fr_FR', '--country=FR', '--time-zone=Europe/Paris',
    '--install-additions=false',
    '--package-selection-adjustment=minimal',
    "--post-install-command=echo $b64 | base64 -d | bash",
    '--start-vm=headless'
  )
  & $vbox @args
  Journal "$Nom : installation automatisee lancee ($Ip)"
}

Creer-VM -Nom 'VM-app'    -Cpu 2 -Ram 4096 -Disque 30720 -Ip "$Reseau.118"
Creer-VM -Nom 'VM-backup' -Cpu 1 -Ram 1024 -Disque 10240 -Ip "$Reseau.218"

# --- 6. Attente de SSH ------------------------------------------------
function Ssh-Ouvert($ip) {
  try {
    $c = New-Object Net.Sockets.TcpClient
    $r = $c.BeginConnect($ip, 22, $null, $null)
    $ok = $r.AsyncWaitHandle.WaitOne(1500, $false) -and $c.Connected
    $c.Close(); return $ok
  } catch { return $false }
}

Journal 'Installation Debian en cours sur les deux VM (comptez 10 a 20 minutes)...'
$fin = (Get-Date).AddMinutes(35)
$a = $false; $b = $false
while ((Get-Date) -lt $fin -and -not ($a -and $b)) {
  Start-Sleep -Seconds 30
  $na = Ssh-Ouvert "$Reseau.118"
  $nb = Ssh-Ouvert "$Reseau.218"
  if ($na -and -not $a) { Journal "VM-app    : SSH repond sur $Reseau.118" }
  if ($nb -and -not $b) { Journal "VM-backup : SSH repond sur $Reseau.218" }
  $a = $na; $b = $nb
  if (-not ($a -and $b)) { Journal ("en attente... app=" + $a + " backup=" + $b) }
}

Journal '=== ETAT FINAL ==='
Journal ("VM-app    SSH $Reseau.118 : " + $(if ($a) { 'OK' } else { 'PAS DE REPONSE' }))
Journal ("VM-backup SSH $Reseau.218 : " + $(if ($b) { 'OK' } else { 'PAS DE REPONSE' }))
Journal ("Identifiants : $Utilisateur / $MotDePasse")
Journal '=== FIN ==='
Read-Host 'Termine. Entree pour fermer'
