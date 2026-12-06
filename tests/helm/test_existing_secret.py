#!/usr/bin/env python3
"""existingSecret values: the runner's OAuth credentials (DPC-64049) and the
cloud credentials (DPC-63340) from Secrets the customer manages.

By default the chart builds <fullname>-config from config.oauthClientId and
config.oauthClientSecret, so the credentials pass through Helm values and sit
in the release record. With existingSecret set the chart creates no Secret and
both places that read it (envFrom and the config volume) point at the named
one instead, so a Secret synced from Azure Key Vault, Secrets Manager or Secret
Manager is what the runner uses. azure.servicePrincipal.existingSecret and
aws.local.existingSecret do the same for <fullname>-azure-sp and
<fullname>-aws-local. Unset, the output must not change.
"""
import copy

import pytest

from test_credential_source import render_notes
from test_script_execution import azure, gcp
from test_shared_platform import base_values, find_kind, render, render_failure  # noqa: F401

EXISTING = 'runner-oauth'


def with_existing_secret(values, oauth=None):
    """existingSecret set; `oauth` replaces config.oauthClient* (None drops
    them, so the chart's placeholder defaults apply)."""
    values = copy.deepcopy(values)
    values['config'] = {'existingSecret': EXISTING, **(oauth or {})}
    return values


def runner_pod_spec(documents):
    deployment = find_kind(documents, 'Deployment', '-app')
    assert deployment is not None, 'runner Deployment not rendered'
    return deployment['spec']['template']['spec']


def secret_refs(documents):
    """(envFrom secretRef names, config-volume secretName) on the runner pod."""
    spec = runner_pod_spec(documents)
    env_from = [e['secretRef']['name'] for e in spec['containers'][0].get('envFrom', [])
                if 'secretRef' in e]
    volume = next(v for v in spec['volumes'] if v['name'] == 'config-volume')
    return env_from, volume['secret']['secretName']


def oauth_key_refs(documents):
    """{env name: (secret name, key)} for the OAuth variables read by secretKeyRef."""
    container = runner_pod_spec(documents)['containers'][0]
    return {
        e['name']: (e['valueFrom']['secretKeyRef']['name'], e['valueFrom']['secretKeyRef']['key'])
        for e in container.get('env', [])
        if e['name'].startswith('OAUTH_') and 'secretKeyRef' in e.get('valueFrom', {})
    }


def oauth_secrets(documents):
    return [d for d in documents if d.get('kind') == 'Secret'
            and 'OAUTH_CLIENT_ID' in (d.get('stringData') or {})]


class TestDefault:
    def test_chart_creates_the_config_secret_from_values(self, base_values):
        documents = render(base_values)
        secrets = oauth_secrets(documents)
        assert [s['metadata']['name'] for s in secrets] == ['test-release-matillion-runner-config']
        assert secrets[0]['stringData'] == {
            'OAUTH_CLIENT_ID': 'test-client-id',
            'OAUTH_CLIENT_SECRET': 'test-client-secret',
        }

    def test_runner_reads_the_chart_secret(self, base_values):
        documents = render(base_values)
        env_from, volume = secret_refs(documents)
        assert env_from == ['test-release-matillion-runner-config']
        assert volume == 'test-release-matillion-runner-config'
        assert oauth_key_refs(documents) == {}

    def test_oauth_values_still_required(self, base_values):
        values = copy.deepcopy(base_values)
        values['config'] = {'oauthClientId': '', 'oauthClientSecret': 'x'}
        assert 'config.oauthClientId is required' in render_failure(values)


class TestExistingSecret:
    @pytest.mark.parametrize('provider', [lambda v: v, azure, gcp], ids=['aws', 'azure', 'gcp'])
    def test_runner_reads_the_named_secret_on_every_cloud(self, base_values, provider):
        """Each key by name, so kubelet refuses to start the container, naming
        the key, when the customer's Secret lacks one; envFrom would start it
        without credentials."""
        documents = render(with_existing_secret(provider(base_values)))
        env_from, volume = secret_refs(documents)
        assert env_from == []
        assert volume == EXISTING
        assert oauth_key_refs(documents) == {
            'OAUTH_CLIENT_ID': (EXISTING, 'OAUTH_CLIENT_ID'),
            'OAUTH_CLIENT_SECRET': (EXISTING, 'OAUTH_CLIENT_SECRET'),
        }

    def test_keys_are_read_in_env_direct_mode(self, base_values):
        values = with_existing_secret(base_values)
        values['dpcAgent']['dpcAgent']['env'] = {
            'direct': [{'name': 'ACCOUNT_ID', 'value': '12345'}],
        }
        assert set(oauth_key_refs(render(values))) == {'OAUTH_CLIENT_ID', 'OAUTH_CLIENT_SECRET'}

    def test_rejects_the_chart_secret_name(self, base_values):
        """Helm would delete it on upgrade, since the release still owns it."""
        values = copy.deepcopy(base_values)
        values['config']['existingSecret'] = 'test-release-matillion-runner-config'
        assert 'helm upgrade would delete it' in render_failure(values)

    @pytest.mark.parametrize('name', [' ', 'Runner-OAuth', 'runner_oauth', '-runner'])
    def test_rejects_an_invalid_secret_name(self, base_values, name):
        values = with_existing_secret(base_values)
        values['config']['existingSecret'] = name
        assert 'is not a valid Secret name' in render_failure(values)

    def test_chart_creates_no_secret_for_the_credentials(self, base_values):
        documents = render(with_existing_secret(base_values))
        assert oauth_secrets(documents) == []
        assert find_kind(documents, 'Secret', '-config') is None

    def test_oauth_values_not_required(self, base_values):
        """The customer has nothing to put in them, and `required` must not
        force a dummy value into the release record."""
        values = with_existing_secret(base_values, {'oauthClientId': '', 'oauthClientSecret': ''})
        _, volume = secret_refs(render(values))
        assert volume == EXISTING

    def test_csi_volume_from_the_readme_reaches_the_runner(self, base_values):
        """The Secrets Store CSI driver only syncs the Secret while a pod mounts
        its volume, so the README example mounts it on the runner itself."""
        values = with_existing_secret(azure(base_values))
        values['extraVolumes'] = [{
            'name': 'runner-oauth',
            'csi': {'driver': 'secrets-store.csi.k8s.io', 'readOnly': True,
                    'volumeAttributes': {'secretProviderClass': 'runner-oauth'}},
        }]
        values['extraVolumeMounts'] = [
            {'name': 'runner-oauth', 'mountPath': '/mnt/runner-oauth', 'readOnly': True},
        ]
        spec = runner_pod_spec(render(values))
        volume = next(v for v in spec['volumes'] if v['name'] == 'runner-oauth')
        assert volume['csi']['volumeAttributes'] == {'secretProviderClass': 'runner-oauth'}
        mounts = {m['name']: m['mountPath'] for m in spec['containers'][0]['volumeMounts']}
        assert mounts['runner-oauth'] == '/mnt/runner-oauth'

    def test_oauth_values_ignored_when_also_set(self, base_values):
        """A values file copied from an example still carries both; they must
        not reach any rendered object."""
        values = with_existing_secret(
            base_values, {'oauthClientId': 'stale-id', 'oauthClientSecret': 'stale-secret'})
        documents = render(values)
        assert 'stale-secret' not in repr(documents)
        assert 'stale-id' not in repr(documents)


FULLNAME = 'test-release-matillion-runner'
CONFIG_SECRET = f'{FULLNAME}-config'
AWS_LOCAL_SECRET = f'{FULLNAME}-aws-local'
AZURE_SP_SECRET = f'{FULLNAME}-azure-sp'

AWS_SECRET_KEYS = {
    'AWS_REGION': 'aws-region',
    'AWS_DEFAULT_REGION': 'aws-region',
    'AWS_ACCESS_KEY_ID': 'aws-access-key-id',
    'AWS_SECRET_ACCESS_KEY': 'aws-secret-access-key',
}
AZURE_SECRET_KEYS = {
    'AZURE_CLIENT_ID': 'client-id',
    'AZURE_CLIENT_SECRET': 'client-secret',
    'AZURE_TENANT_ID': 'tenant-id',
}


def secrets(documents):
    return {doc['metadata']['name']: doc for doc in documents if doc.get('kind') == 'Secret'}


def runner_container(values):
    return runner_pod_spec(render(values))['containers'][0]


def container_secret_refs(container):
    env_from = {source['secretRef']['name']
                for source in container.get('envFrom', []) if 'secretRef' in source}
    env = {entry['valueFrom']['secretKeyRef']['name']
           for entry in container.get('env', [])
           if 'secretKeyRef' in entry.get('valueFrom', {})}
    return env_from | env


def secret_key_refs(container):
    """{env name: (secret name, key)} for env entries read from a Secret."""
    return {entry['name']: (entry['valueFrom']['secretKeyRef']['name'],
                            entry['valueFrom']['secretKeyRef']['key'])
            for entry in container.get('env', [])
            if 'secretKeyRef' in entry.get('valueFrom', {})}


def static_aws(values):
    values = copy.deepcopy(values)
    values['serviceAccount'] = {'roleArn': ''}
    values['aws'] = {'local': {'enabled': True, 'region': 'eu-west-1',
                               'accessKeyId': 'AKIAEXAMPLE', 'secretAccessKey': 'secret'}}
    return values


def static_aws_existing_secret(values, name='ext-aws-local'):
    values = copy.deepcopy(values)
    values['serviceAccount'] = {'roleArn': ''}
    values['aws'] = {'local': {'enabled': True, 'existingSecret': name}}
    return values


def azure_sp(values):
    values = copy.deepcopy(values)
    values['cloudProvider'] = 'azure'
    values.pop('serviceAccount', None)
    values['azure'] = {
        'workloadIdentity': {'enabled': False},
        'servicePrincipal': {'enabled': True, 'clientId': 'c', 'clientSecret': 's', 'tenantId': 't'},
    }
    return values


def azure_sp_existing_secret(values, name='ext-azure-sp'):
    values = azure_sp(values)
    values['azure']['servicePrincipal'] = {'enabled': True, 'existingSecret': name}
    return values


class TestCloudSecretDefaultsUnchanged:
    """With no existingSecret set the chart renders its own cloud Secrets as before."""

    def test_aws_local_secret_rendered_and_referenced(self, base_values):
        values = static_aws(base_values)
        assert AWS_LOCAL_SECRET in secrets(render(values))
        refs = secret_key_refs(runner_container(values))
        assert {name: refs.get(name) for name in AWS_SECRET_KEYS} == {
            name: (AWS_LOCAL_SECRET, key) for name, key in AWS_SECRET_KEYS.items()}

    def test_azure_sp_secret_rendered_and_referenced(self, base_values):
        values = azure_sp(base_values)
        assert AZURE_SP_SECRET in secrets(render(values))
        refs = secret_key_refs(runner_container(values))
        assert {name: refs.get(name) for name in AZURE_SECRET_KEYS} == {
            name: (AZURE_SP_SECRET, key) for name, key in AZURE_SECRET_KEYS.items()}


class TestAwsLocalExistingSecret:

    def test_no_chart_secret_and_env_reads_the_named_secret(self, base_values):
        values = static_aws_existing_secret(base_values)
        assert not [name for name in secrets(render(values)) if name.endswith('-aws-local')]
        refs = secret_key_refs(runner_container(values))
        assert {name: refs.get(name) for name in AWS_SECRET_KEYS} == {
            name: ('ext-aws-local', key) for name, key in AWS_SECRET_KEYS.items()}

    def test_notes_name_the_named_secret(self, base_values):
        notes = render_notes(static_aws_existing_secret(base_values))
        assert 'ext-aws-local secret' in notes
        assert AWS_LOCAL_SECRET not in notes

    def test_no_effect_outside_static(self, base_values):
        values = copy.deepcopy(base_values)
        values['aws'] = {'local': {'existingSecret': 'ext-aws-local'}}
        refs = secret_key_refs(runner_container(values))
        assert not set(AWS_SECRET_KEYS) & set(refs)
        assert 'ext-aws-local' not in container_secret_refs(runner_container(values))


class TestAzureSpExistingSecret:

    def test_no_chart_secret_and_env_reads_the_named_secret(self, base_values):
        values = azure_sp_existing_secret(base_values)
        assert not [name for name in secrets(render(values)) if name.endswith('-azure-sp')]
        refs = secret_key_refs(runner_container(values))
        assert {name: refs.get(name) for name in AZURE_SECRET_KEYS} == {
            name: ('ext-azure-sp', key) for name, key in AZURE_SECRET_KEYS.items()}

    def test_no_effect_when_service_principal_disabled(self, base_values):
        values = copy.deepcopy(base_values)
        values['cloudProvider'] = 'azure'
        values.pop('serviceAccount', None)
        values['azure'] = {
            'workloadIdentity': {'enabled': True, 'clientId': 'wi-client'},
            'servicePrincipal': {'enabled': False, 'existingSecret': 'ext-azure-sp'},
        }
        container = runner_container(values)
        assert 'AZURE_CLIENT_SECRET' not in {entry['name'] for entry in container.get('env', [])}
        assert 'ext-azure-sp' not in container_secret_refs(container)


class TestAllThreeIndependent:

    def test_config_existing_secret_keeps_aws_local_secret(self, base_values):
        values = with_existing_secret(static_aws(base_values))
        assert AWS_LOCAL_SECRET in secrets(render(values))

    def test_aws_local_existing_secret_keeps_config_secret(self, base_values):
        assert CONFIG_SECRET in secrets(render(static_aws_existing_secret(base_values)))

    def test_cloud_existing_secrets_keep_the_oauth_key_refs(self, base_values):
        values = with_existing_secret(static_aws_existing_secret(base_values))
        refs = secret_key_refs(runner_container(values))
        assert refs['OAUTH_CLIENT_ID'] == (EXISTING, 'OAUTH_CLIENT_ID')
        assert refs['AWS_ACCESS_KEY_ID'] == ('ext-aws-local', 'aws-access-key-id')
