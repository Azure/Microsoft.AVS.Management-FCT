<#
.SYNOPSIS
    Setting the right parameters for setting up the AD DS.
.PARAMETER DomainName
    The fully qualified domain name (FQDN) of the new domain.
.PARAMETER DomainNetBIOSName
    The NetBIOS name of the new domain.
.PARAMETER Username
    The username of an account with sufficient privileges to add a new domain.
.PARAMETER KeyVaultName
    The name of the Key Vault that holds the password for the Username account (also used as the
    DSRM password). The password is read in-guest using the VM's managed identity so it is never
    passed on the command line.
.PARAMETER SecretName
    The name of the Key Vault secret that holds the password.
.EXAMPLE
    .\adds_install.ps1 -DomainName "VM.contoso.com" -DomainNetBIOSName "contoso" -Username "bob" -KeyVaultName "fctkvexample"
#>
Param(
    [Parameter(Mandatory = $true)]
    [string]$DomainName,

    [Parameter(Mandatory = $true)]
    [string]$DomainNetBIOSName,

    [Parameter(Mandatory = $true)]
    [string]$Username,

    [Parameter(Mandatory = $true)]
    [string]$KeyVaultName,

    [Parameter(Mandatory = $false)]
    [string]$SecretName = "ldap-password"
)

<#
.SYNOPSIS
    Reads a secret from Key Vault using the VM's system-assigned managed identity.
.DESCRIPTION
    Obtains a token from the Azure Instance Metadata Service and reads the secret through the
    Key Vault REST API. Retries to tolerate role assignment propagation delay.
.OUTPUTS
    System.Security.SecureString
#>
function Get-KeyVaultSecret {
    param(
        [Parameter(Mandatory = $true)]
        [string]$VaultName,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [int]$MaxAttempts = 10,

        [int]$DelaySeconds = 30
    )

    $tokenUri = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fvault.azure.net"
    $secretUri = "https://$VaultName.vault.azure.net/secrets/${Name}?api-version=7.4"

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $token = (Invoke-RestMethod -Uri $tokenUri -Headers @{ Metadata = "true" } -Method Get -UseBasicParsing).access_token
            $secret = Invoke-RestMethod -Uri $secretUri -Headers @{ Authorization = "Bearer $token" } -Method Get -UseBasicParsing
            $secureValue = ConvertTo-SecureString -String $secret.value -AsPlainText -Force
            Write-Host "[Get-KeyVaultSecret] Retrieved secret '$Name' from Key Vault '$VaultName'."
            return $secureValue
        }
        catch {
            Write-Warning "[Get-KeyVaultSecret] Attempt $attempt of $MaxAttempts to read secret '$Name' from '$VaultName' failed: $($_.Exception.Message)"
            if ($attempt -eq $MaxAttempts) {
                throw
            }
            Start-Sleep -Seconds $DelaySeconds
        }
        finally {
            $token = $null
            $secret = $null
        }
    }
}

$Password = Get-KeyVaultSecret -VaultName $KeyVaultName -Name $SecretName

<#
.SYNOPSIS
    Main function that installs and sets up ADDS on a server.
.DESCRIPTION
    This function installs the Active Directory module and sets up ADDS on a server. 
.INPUTS 
    None
.PARAMETER None
.EXAMPLE
    Install-ADDS
#>
function Install-ADDS {
    if ((Get-WindowsFeature -Name AD-Domain-Services).Installed) {
        try {
            Get-ADUser -Identity $Username
            Write-Host "[Install-ADDS] User $Username exists."
        }
        catch {
            # Create a new user
            New-ADUser -Name $Username -AccountPassword $Password -Enabled $true -ChangePasswordAtLogon $false
            Write-Host "[New-ADDS] A new user has been created."
        }
    }
    else {
        Install-WindowsFeature -Name AD-Domain-Services -IncludeManagementTools -Restart:$false -Confirm:$false
        Write-Host "[Install-ADModules] Active Directory module has been installed."
        Install-ADDSForest -DomainName $DomainName -DomainNetBIOSName $DomainNetBIOSName -SafeModeAdministratorPassword $Password -SkipPreChecks -NoRebootOnCompletion:$true -Force:$true -SkipAutoConfigureDns:$true
        Write-Host "[Install-ADDS] Server has been promoted to domain controller. The server must be restarted before the Active Directory module can be used."
    }
}

<#
.SYNOPSIS
    Mitigates ADV190023 (QID 91564) by enabling LDAP channel binding.
.DESCRIPTION
    Sets LdapEnforceChannelBinding to 1 (when supported) under
    HKLM\SYSTEM\CurrentControlSet\Services\NTDS\Parameters.
    Value 1 = accept channel binding when provided but do not require it
    (compatible with clients that don't yet support CBT).
    Requires KB4034879 or later to be effective.
.LINK
    https://support.microsoft.com/en-us/topic/2020-ldap-channel-binding-and-ldap-signing-requirements-for-windows-ef185fb8-00f7-167d-744c-f299a66fc00a
#>
function Set-LdapChannelBinding {
    $RegPath  = "HKLM:\SYSTEM\CurrentControlSet\Services\NTDS\Parameters"
    $RegName  = "LdapEnforceChannelBinding"
    $RegValue = 1   # 0 = disabled, 1 = when supported, 2 = always

    if (-not (Test-Path $RegPath)) {
        Write-Warning "[Set-LdapChannelBinding] NTDS parameters key not found — skipping (DC may not be promoted yet)."
        return
    }

    $current = Get-ItemProperty -Path $RegPath -Name $RegName -ErrorAction SilentlyContinue
    if ($null -ne $current -and $current.$RegName -eq $RegValue) {
        Write-Host "[Set-LdapChannelBinding] LdapEnforceChannelBinding is already set to $RegValue."
        return
    }

    Set-ItemProperty -Path $RegPath -Name $RegName -Value $RegValue -Type DWord
    Write-Host "[Set-LdapChannelBinding] LdapEnforceChannelBinding set to $RegValue (ADV190023 mitigation)."
}

Install-ADDS
Set-LdapChannelBinding
