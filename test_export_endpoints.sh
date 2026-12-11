#!/bin/bash
#****************************************************************************
# *
# * If not stated otherwise in this file or this component's LICENSE file
# * the following copyright and licenses apply:
# *
# * Copyright 2026 RDK Management
# *
# * Licensed under the Apache License, Version 2.0 (the "License");
# * you may not use this file except in compliance with the License.
# * You may obtain a copy of the License at
# *
# *
# * http://www.apache.org/licenses/LICENSE-2.0
# *
# * Unless required by applicable law or agreed to in writing, software
# * distributed under the License is distributed on an "AS IS" BASIS,
# * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# * See the License for the specific language governing permissions and
# * limitations under the License.
# *
#****************************************************************************


echo "=== Testing Export Endpoints ==="
echo

echo "1. Testing /export/raft_config with allocation_id=1"
curl -s "http://localhost:5000/export/raft_config?allocation_id=1" | head -20
echo
echo "---"
echo

echo "2. Testing /export/python_raft_config with allocation_id=1"
curl -s "http://localhost:5000/export/python_raft_config?allocation_id=1" | head -30
echo
echo "---"
echo

echo "3. Testing error case - no parameters"
curl -s "http://localhost:5000/export/raft_config"
echo
echo

echo "All tests complete!"
