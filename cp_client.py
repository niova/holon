import requests

from ansible.errors import AnsibleError

'''
Client registration with the TiDB control plane (CP). The CP runs each
client's writes in order: a write carries X-Client-Id and X-Seq-No, and the
niova clients take their id from NIOVA_BLOCK_CP_CLIENT_ID. An id belongs to the
user who registered it, and only one process may use it at a time.
'''
def register_cp_client(base_url, token, timeout=10):
    '''
    Returns a new client id, whose first write is seq 1. Returns None if the
    CP has no /api/clients, i.e. it does not sequence writes.
    '''
    url = f"{base_url}/api/clients"
    headers = {"Authorization": f"Bearer {token}"} if token else {}

    try:
        response = requests.post(url, headers=headers, timeout=timeout)
        if response.status_code == 404:
            return None
        client_id = (response.json().get("payload") or {}).get("client_id")
    except (requests.exceptions.RequestException, ValueError) as exc:
        raise AnsibleError(f"CP client registration at {url} failed: {exc}")

    if not client_id:
        raise AnsibleError(
            f"CP client registration at {url} failed "
            f"[{response.status_code}]: {response.text}"
        )

    return client_id

def register_cp_client_as(base_url, username, password, timeout=10):
    '''
    Same as register_cp_client(), but logs in first.
    '''
    url = f"{base_url}/users/login"

    try:
        response = requests.post(
            url,
            json={"username": username, "password": password},
            timeout=timeout,
        )
        token = (response.json().get("payload") or {}).get("access_token")
    except (requests.exceptions.RequestException, ValueError) as exc:
        raise AnsibleError(f"CP login at {url} failed: {exc}")

    if not token:
        raise AnsibleError(
            f"CP login at {url} as {username} failed [{response.status_code}]"
        )

    return register_cp_client(base_url, token, timeout)
