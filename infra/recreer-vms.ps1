# =====================================================================
#  Recrée VM-app et VM-backup en journalisant TOUTE la sortie de
#  VBoxManage. La premiere tentative avait echoue sans rien dire :
#  le code retour n'etait pas verifie.
# =====================================================================

$ErrorActionPreference = 'Continue'
$Racine     = Split-Path -Parent $MyInvocation.MyCommand.Definition
$Log        = Join-Path $Racine 'install.log'
$DossierIso = Join-Path $env:USERPROFILE 'Documents\sae502-iso'
$iso        = Join-Path $DossierIso 'debian-netinst.iso'
$Reseau     = '192.168.119'
$MotDePasse = 'sae502'
$Utilisateur= 'ewan'

function Journal($m) {
  $l = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $m
  Write-Host $l
  Add-Content -Path $Log -Value $l -Encoding utf8
}

# Lance VBoxManage, journalise tout, et s'arrete net en cas d'echec.
function Vbox {
  param([string[]]$Arguments, [switch]$Tolerant)
  $sortie = & $script:vbox @Arguments 2>&1
  foreach ($ligne in $sortie) { if ("$ligne".Trim()) { Journal ("    | " + $ligne) } }
  if ($LASTEXITCODE -ne 0 -and -not $Tolerant) {
    Journal ("    ECHEC (code $LASTEXITCODE) : VBoxManage " + ($Arguments -join ' '))
    throw "VBoxManage a echoue"
  }
}

Add-Content -Path $Log -Value '' -Encoding utf8
Journal '=== RECREATION DES VM ==='

$script:vbox = "$env:ProgramFiles\Oracle\VirtualBox\VBoxManage.exe"
if (-not (Test-Path $iso)) { Journal "ERREUR : ISO absente ($iso)"; Read-Host 'Entree'; exit 1 }
Journal ("ISO : {0:N0} Mo" -f ((Get-Item $iso).Length / 1MB))

$hostonly = $null
$nom = $null
foreach ($l in (& $script:vbox list hostonlyifs)) {
  if ($l -match '^Name:\s*(.+)$')      { $nom = $Matches[1].Trim() }
  if ($l -match '^IPAddress:\s*(.+)$') { if ($Matches[1].Trim() -eq "$Reseau.1") { $hostonly = $nom } }
}
if (-not $hostonly) { Journal 'ERREUR : interface host-only 192.168.119.1 introuvable'; Read-Host 'Entree'; exit 1 }
Journal "Interface host-only : $hostonly"

# --- Suppression des VM existantes -----------------------------------
foreach ($v in @('VM-app', 'VM-backup')) {
  if ((& $script:vbox list vms) -match ([regex]::Escape('"' + $v + '"'))) {
    Journal "Suppression de $v"
    Vbox @('controlvm', $v, 'poweroff') -Tolerant
    Start-Sleep -Seconds 3
    Vbox @('unregistervm', $v, '--delete') -Tolerant
  }
}
Start-Sleep -Seconds 2

# --- Creation ---------------------------------------------------------
function Creer-VM {
  param([string]$Nom, [int]$Cpu, [int]$Ram, [int]$Disque, [string]$Ip)

  Journal "--- $Nom ---"
  Vbox @('createvm', '--name', $Nom, '--ostype', 'Debian_64', '--register')

  Vbox @('modifyvm', $Nom,
         '--cpus', "$Cpu", '--memory', "$Ram", '--vram', '16',
         '--nic1', 'nat', '--nictype1', '82540EM',
         '--nic2', 'hostonly', '--nictype2', '82540EM', '--hostonlyadapter2', $hostonly,
         '--graphicscontroller', 'vmsvga', '--rtcuseutc', 'on',
         '--boot1', 'dvd', '--boot2', 'disk', '--boot3', 'none', '--boot4', 'none')

  $vdi = Join-Path $env:USERPROFILE "VirtualBox VMs\$Nom\$Nom.vdi"
  Vbox @('createmedium', 'disk', '--filename', $vdi, '--size', "$Disque", '--format', 'VDI')
  Vbox @('storagectl', $Nom, '--name', 'SATA', '--add', 'sata', '--controller', 'IntelAhci', '--portcount', '2')
  Vbox @('storageattach', $Nom, '--storagectl', 'SATA', '--port', '0', '--device', '0', '--type', 'hdd', '--medium', $vdi)

  # Lecteur optique explicite : l'installateur sans surveillance a besoin
  # d'un emplacement ou monter l'ISO. C'est ce qui manquait.
  Vbox @('storagectl', $Nom, '--name', 'IDE', '--add', 'ide', '--controller', 'PIIX4')
  Vbox @('storageattach', $Nom, '--storagectl', 'IDE', '--port', '1', '--device', '0', '--type', 'dvddrive', '--medium', $iso)

  Journal "$Nom : materiel pret, preparation de l'installation"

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

  Vbox @('unattended', 'install', $Nom,
         "--iso=$iso",
         "--user=$Utilisateur",
         "--password=$MotDePasse",
         '--full-user-name=Ewan Dubois',
         "--hostname=$($Nom.ToLower()).sae502.local",
         '--locale=fr_FR', '--country=FR', '--time-zone=Europe/Paris',
         '--install-additions=false',
         "--post-install-command=echo $b64 | base64 -d | bash",
         '--start-vm=headless')

  Journal "$Nom : installation lancee ($Ip)"
}

try {
  Creer-VM -Nom 'VM-app'    -Cpu 2 -Ram 4096 -Disque 30720 -Ip "$Reseau.118"
  Creer-VM -Nom 'VM-backup' -Cpu 1 -Ram 1024 -Disque 10240 -Ip "$Reseau.218"
} catch {
  Journal ("ARRET : " + $_.Exception.Message)
  Read-Host 'Entree pour fermer'
  exit 1
}

function Ssh-Ouvert($ip) {
  try {
    $c = New-Object Net.Sockets.TcpClient
    $r = $c.BeginConnect($ip, 22, $null, $null)
    $ok = $r.AsyncWaitHandle.WaitOne(1500, $false) -and $c.Connected
    $c.Close(); return $ok
  } catch { return $false }
}

Journal 'Installation en cours...'
$fin = (Get-Date).AddMinutes(35); $a = $false; $b = $false
while ((Get-Date) -lt $fin -and -not ($a -and $b)) {
  Start-Sleep -Seconds 45
  $na = Ssh-Ouvert "$Reseau.118"; $nb = Ssh-Ouvert "$Reseau.218"
  if ($na -and -not $a) { Journal "VM-app    : SSH repond" }
  if ($nb -and -not $b) { Journal "VM-backup : SSH repond" }
  $a = $na; $b = $nb
  if (-not ($a -and $b)) { Journal ("  attente  app=$a  backup=$b") }
}
Journal ("FIN  VM-app=" + $(if($a){'OK'}else{'KO'}) + "  VM-backup=" + $(if($b){'OK'}else{'KO'}))
Read-Host 'Entree pour fermer'
