import Foundation

/// The web page's Runs on: which of the cluster's Macs runs a tab.
extension RemoteControlServer {
    static let webAppDeviceScript = #"""
    // Runs on: the cluster's Macs, and why another one can't take the tab. Picking one moves the tab at once.
    async function showTabDevices(item){const label=$("tabDeviceLabel"),picker=$("tabDevice"),note=$("tabDeviceNote");label.classList.add("hidden");note.classList.add("hidden");
      if(clusterDevices.length<2||item.isMuse||item.isLocalPrivate)return;
      try{const data=await api(`/api/v1/sessions/${item.id}/placement`);if(editingTab?.id!==item.id)return;const devices=data.devices||[],busy=Boolean(item.isStreaming||item.checksRunning);
        picker.replaceChildren(...devices.map(device=>{const option=document.createElement("option");option.value=device.id;option.textContent=device.name;option.disabled=!device.current&&(!device.eligible||busy);return option}));
        const here=devices.find(device=>device.current);picker.value=here?.id||"";picker.dataset.current=picker.value;picker.disabled=Boolean(data.moving||data.reason||busy);label.classList.toggle("hidden",devices.length<2);
        note.textContent=item.device?.state==="failed"?item.device.message||"The tab couldn't move.":data.moving?"This tab is moving.":data.reason||(busy?"This tab is working. Wait until it is done, or stop it, then move it.":devices.filter(device=>device.reason).map(device=>device.reason).join(" "));
        note.classList.toggle("hidden",devices.length<2||!note.textContent)}catch{}}
    $("tabDevice").onchange=async()=>{const item=editingTab,picker=$("tabDevice");if(!item||picker.value===picker.dataset.current)return;picker.disabled=true;$("tabError").textContent="";
      try{await api(`/api/v1/sessions/${item.id}/placement`,{method:"POST",body:JSON.stringify({deviceID:picker.value})});if(editingTab===item){$("tabEditor").close();editingTab=null}await refresh()}
      catch(error){$("tabError").textContent=error.message;picker.value=picker.dataset.current;picker.disabled=false}};
    """#
}
